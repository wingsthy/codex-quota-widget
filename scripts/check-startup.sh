#!/bin/bash
# Optional, read-only startup check. Run with /bin/bash on the affected Mac.
# No opening the app, Apple events, system setting changes, temporary files or network.
set -u
set -o pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
name='Codex Quota Overlay.app'
printf 'Codex Quota Overlay | macOS %s | %s\n' "$(sw_vers -productVersion)" "$(uname -m)"
for folder in "$HOME/Applications" /Applications; do
    label='shared'
    if [[ "$folder" != /Applications ]]; then label='personal'; fi
    app="$folder/$name"
    if [[ -L "$app" ]]; then
        printf '%s: link (not inspected)\n' "$label"
    elif [[ -d "$app" ]]; then
        version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist" 2>/dev/null) || version=unknown
        [[ "$version" =~ ^[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}$ ]] || version=unknown
        # Integrity does not establish trust or mean Gatekeeper approved launch.
        if codesign --verify --strict --deep "$app" >/dev/null 2>&1; then integrity=ok; else integrity=unverified; fi
        printf '%s: version=%s integrity=%s\n' "$label" "$version" "$integrity"
    else
        printf '%s: not found\n' "$label"
    fi
done
# Correlate only locally. A PID can be reused, so reject entries from before
# its current launch. Discard all executable paths before looking up events.
if ! live=$(ps -ww -U "$(id -u)" -o pid=,lstart=,comm= 2>/dev/null | awk '
    BEGIN {split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", names, " "); for (i=1;i<=12;i++) month[names[i]]=i}
    /\/Codex Quota Overlay\.app\/Contents\/MacOS\/CodexQuotaOverlay$/ && $1 ~ /^[0-9]+$/ && ($3 in month) {
        pid=$1
        start=sprintf("%04d-%02d-%02d %s",$6,month[$3],$4,$5)
        path=index($0, "/")
        if (!path) next
        $0=substr($0,path)
        if (index($0,"/AppTranslocation/")) kind="translocated"
        else if (index($0,"/Volumes/")==1) kind="volume"
        else if (index($0,ENVIRON["HOME"] "/Applications/")==1 || index($0,"/Applications/")==1) kind="installed"
        else kind="other"
        print pid,kind,start
    }
';); then live=unavailable; fi
printf 'Recent signals (15 min, may span multiple launches; no signal does not imply denial)\n'
predicate='(subsystem == "com.wingsthy.codex.quotaoverlay" AND category == "startup") OR ((process == "syspolicyd" OR process == "kernel") AND (eventMessage CONTAINS "com.wingsthy.codex.quotaoverlay" OR eventMessage CONTAINS "/Codex Quota Overlay.app/Contents/MacOS/CodexQuotaOverlay"))'
if ! { printf '%s\n' "$live"; /usr/bin/log show --style compact --last 15m --predicate "$predicate" 2>/dev/null; } | awk '
    /^unavailable$/ {unknown=1;next}
    /^[0-9]+ (installed|translocated|volume|other) / {
        ids[++total]=$1; kind[$1]=$2; ++count[$2]; start[$1]=$3 " " $4; next
    }
    {
        state = ""
        if ($0 ~ /syspolicyd/ && $0 ~ /com\.wingsthy\.codex\.quotaoverlay([, )]|$)/) {
            if (index($0, "Prompt shown")) state="system-prompt"
            if (index($0, "Adding Gatekeeper denial breadcrumb")) state="system-denial"
        } else if ($0 ~ /kernel/ && index($0, "/Codex Quota Overlay.app/Contents/MacOS/CodexQuotaOverlay") && index($0, "Launch Constraint Violation")) {
            state="launch-constraint"
        } else if (index($0, "com.wingsthy.codex.quotaoverlay:startup")) {
            if (index($0, "\"event\":\"startup\"") && match($0, /"state":"(entered|image|installed|requested|pending|ready|reopened|existing|unconfirmed|statusWindow)"/))
                state=substr($0,RSTART+9,RLENGTH-10)
            else if (index($0, "Overlay instance: duplicate-blocked")) state="duplicate-blocked"
            else if (index($0, "Overlay instance: lock-unavailable")) state="lock-unavailable"
            if (state != "" && match($0, /CodexQuotaOverlay\[[0-9]+[:\]]/)) {
                token=substr($0,RSTART,RLENGTH)
                sub(/^.*\[/,"",token)
                id=token+0
                if ((id in start) && substr($0,1,19) >= start[id]) last[id]=state
            }
        }
        if (state != "" && match($0, /[0-9][0-9]:[0-9][0-9]:[0-9][0-9]/))
            lines[n++ % 24]=substr($0,RSTART,8) " " state
    }
    END {
        if (unknown) print "snapshot unavailable"
        else printf "snapshot installed=%d translocated=%d volume=%d other=%d\n", count["installed"],count["translocated"],count["volume"],count["other"]
        for (i=1;i<=total;i++) {
            id=ids[i]
            printf "current %s: %s\n",kind[id],(id in last ? last[id] : "no matching startup signal")
        }
        if (n == 0) print "no matching visible events"
        for (i=(n>24 ? n-24 : 0); i<n; i++) print lines[i % 24]
    }
'; then printf 'log query unavailable\n'; fi
