from contextlib import redirect_stdout
from io import StringIO
import unittest

from benchmarks import installed_startup


def sample(time, *, active=True, visible=False, overlap=False):
    result = {'time': time, 'active': active, 'width': 1000}
    if visible:
        result['deltaX'] = 0
    if overlap:
        result['exposureUnconfirmed'] = True
    return result


class VisibilityObservationTests(unittest.TestCase):
    def test_confirmed_gap_survives_a_focus_change(self):
        samples = [sample(time) for time in [0.1, 0.5, 0.9, 1.3, 1.7, 2.1, 2.3]]
        samples.append(sample(2.4, active=False))
        gap, = installed_startup.visibility_gaps(samples)
        self.assertAlmostEqual(gap.lower_bound, 2.2)
        self.assertIsNone(gap.visible_at)

    def test_sampling_interruption_does_not_extend_missing_duration(self):
        samples = [sample(0.1), sample(0.2), sample(3.0), sample(3.1, visible=True)]
        first, second = installed_startup.visibility_gaps(samples)
        self.assertAlmostEqual(first.lower_bound, 0.1)
        self.assertIsNone(first.visible_at)
        self.assertEqual(second.start, 3.0)
        self.assertEqual(second.visible_at, 3.1)

    def test_window_overlap_ends_a_gap_without_claiming_exposure(self):
        samples = [sample(0.1), sample(0.2), sample(0.3, visible=True, overlap=True),
                   sample(0.4, visible=True)]
        gap, = installed_startup.visibility_gaps(samples)
        self.assertEqual(gap.last_missing, 0.2)
        self.assertIsNone(gap.visible_at)

    def test_two_second_boundary_can_fall_between_samples(self):
        samples = [sample(0, visible=True)]
        samples.extend(sample(time) for time in [0.1, 0.5, 0.9, 1.3, 1.7, 1.98])
        samples.append(sample(2.05, visible=True))
        gap, = installed_startup.visibility_gaps(samples)
        self.assertLess(gap.lower_bound, 2)
        self.assertLess(gap.visible_at - gap.start, 2)
        self.assertGreater(gap.upper_bound, 2)

    def test_layout_exposure_after_shield_is_kept(self):
        before = dict(sample(0, visible=True, overlap=True), exposureBlocker='shielded')
        after = sample(0.1, visible=True)
        self.assertEqual(installed_startup.visible_layout_samples([before, after]), [after])

    def test_only_unconfirmed_exposure_is_blocked_not_a_layout_failure(self):
        shielded = dict(sample(0, overlap=True), exposureBlocker='shielded')
        unknown_hit = dict(sample(0.1, overlap=True), exposureBlocker='hitUnconfirmed')
        output = StringIO()
        with redirect_stdout(output), self.assertRaises(SystemExit) as failure:
            installed_startup.visible_layout_samples([shielded, unknown_hit])
        self.assertEqual(failure.exception.code, 4)
        self.assertIn('hitUnconfirmed, shielded', output.getvalue())


class SidebarRecoveryObservationTests(unittest.TestCase):
    @staticmethod
    def samples(*, visible_at=1.8):
        ticks = [index / 10 for index in range(7, round(visible_at * 10) + 1)]
        return [dict(sample(stamp, visible=stamp < 1 or stamp >= visible_at),
                     sampleUptime=stamp, hostWindow=42) for stamp in ticks]

    @staticmethod
    def events(*, apply_at=1.72, hit=True):
        covered = {'event': 'placement-recovery', 'state': 'result', 'episode': '2',
                   'sidebar': 'true', 'sidebar_hit': str(hit).lower(), 'question': None,
                   'lookup_at_ms': '1079', 'result_at_ms': '1160', 'ordered': 'false', 'interrupted': 'false'}
        aligned = dict(covered, sidebar='false', sidebar_hit='false', anchor='native-ring', editor='true',
                       fresh_anchor='true', outcome='aligned', ordered='true',
                       lookup_at_ms=str(round(apply_at * 1000) - 30), result_at_ms=str(round(apply_at * 1000)))
        return [(500, covered), (800, aligned)]

    def test_actual_sidebar_hit_and_first_confirmed_visibility_establish_upper_bound(self):
        upper_bound, = installed_startup.sidebar_recovery_bounds(self.samples(), self.events()).upper
        self.assertAlmostEqual(upper_bound, 0.721)

    def test_latched_coverage_is_not_a_fresh_sidebar_hit(self):
        self.assertEqual(installed_startup.sidebar_recovery_bounds(self.samples(), self.events(hit=False)).upper, [])

    def test_last_fresh_hit_is_used_after_a_longer_sidebar_hold(self):
        cover, aligned = self.events()
        earlier = dict(cover[1], lookup_at_ms='980', result_at_ms='1002')
        upper_bound, = installed_startup.sidebar_recovery_bounds(self.samples(), [(1, earlier), cover, aligned]).upper
        self.assertAlmostEqual(upper_bound, 0.721)

    def test_probe_does_not_join_samples_across_an_observation_gap(self):
        samples = [entry for entry in self.samples() if entry['sampleUptime'] not in {1.2, 1.3, 1.4, 1.5, 1.6}]
        self.assertEqual(installed_startup.sidebar_recovery_bounds(samples, self.events()).upper, [])

    def test_shield_or_window_switch_cannot_establish_recovery(self):
        for change in ({'exposureUnconfirmed': True, 'exposureBlocker': 'shielded'}, {'hostWindow': 43}):
            with self.subTest(change=change):
                samples = self.samples()
                samples[-2].update(change)
                self.assertEqual(installed_startup.sidebar_recovery_bounds(samples, self.events()).upper, [])

    def test_switch_between_the_cover_lookup_and_next_sample_invalidates_the_pair(self):
        samples = self.samples()
        for entry in samples:
            if entry['sampleUptime'] <= 1.079:
                entry['hostWindow'] = 41
        self.assertEqual(installed_startup.sidebar_recovery_bounds(samples, self.events()).upper, [])

    def test_layout_generation_change_in_same_host_invalidates_the_pair(self):
        cover, aligned = self.events()
        cover[1]['window_generation'] = '8'
        aligned[1]['window_generation'] = '9'
        self.assertEqual(installed_startup.sidebar_recovery_bounds(self.samples(), [cover, aligned]).upper, [])
        aligned[1]['window_generation'] = '8'
        upper_bound, = installed_startup.sidebar_recovery_bounds(self.samples(), [cover, aligned]).upper
        self.assertAlmostEqual(upper_bound, 0.721)

    def test_hidden_sample_must_follow_the_covered_result(self):
        samples = self.samples(visible_at=1.2)
        self.assertEqual(installed_startup.sidebar_recovery_bounds(samples, self.events(apply_at=1.2)).upper, [])

    def test_question_card_breaks_a_sidebar_recovery_pair(self):
        cover, aligned = self.events()
        card = dict(cover[1], lookup_at_ms='1330', result_at_ms='1400', question='clearance')
        self.assertEqual(installed_startup.sidebar_recovery_bounds(self.samples(), [cover, (600, card), aligned]).upper, [])

    def test_late_upper_bound_is_inconclusive_without_observing_anchor_exposure(self):
        with redirect_stdout(StringIO()), self.assertRaises(SystemExit) as failure:
            installed_startup.check_sidebar_recovery_samples(self.samples(visible_at=3.2), self.events(apply_at=3.11))
        self.assertEqual(failure.exception.code, 4)

    def test_confirmed_anchor_with_no_indicator_for_over_two_seconds_is_a_failure(self):
        cover, aligned = self.events()
        aligned[1]['read_ms'] = '20'
        samples = self.samples(visible_at=4.0)[:-1]
        output = StringIO()
        with redirect_stdout(output), self.assertRaisesRegex(RuntimeError, 'verified anchor'):
            installed_startup.check_sidebar_recovery_samples(samples, [cover, aligned])
        self.assertIn('2.100s', output.getvalue())

    def test_confirmed_missing_time_can_include_delay_before_application(self):
        cover, aligned = self.events(apply_at=4.11)
        aligned[1].update(lookup_at_ms='1690', read_ms='20')
        samples = self.samples(visible_at=4.2)
        bounds = installed_startup.sidebar_recovery_bounds(samples, [cover, aligned])
        missing, = bounds.confirmed_missing
        self.assertAlmostEqual(missing, 2.3)

    def test_reopening_sidebar_before_the_next_visible_sample_invalidates_the_pair(self):
        cover, aligned = self.events()
        reopened = dict(cover[1], episode='3', lookup_at_ms='1740', result_at_ms='1780')
        with redirect_stdout(StringIO()), self.assertRaises(SystemExit) as failure:
            installed_startup.check_sidebar_recovery_samples(self.samples(), [cover, aligned, (801, reopened)])
        self.assertEqual(failure.exception.code, 4)

    def test_unknown_exposure_interrupts_the_confirmed_missing_interval(self):
        cover, aligned = self.events()
        aligned[1]['read_ms'] = '20'
        samples = self.samples(visible_at=4.0)[:-1]
        samples[-2]['exposureUnconfirmed'] = True
        with redirect_stdout(StringIO()), self.assertRaises(SystemExit) as failure:
            installed_startup.check_sidebar_recovery_samples(samples, [cover, aligned])
        self.assertEqual(failure.exception.code, 4)


class CadenceObservationTests(unittest.TestCase):
    def test_stable_background_and_one_background_transition(self):
        stable = [(stamp, False) for stamp in range(9, 72)]
        self.assertEqual(installed_startup.cadence_state(10.5, 70.5, stable), (False, False))
        transition = [(stamp, stamp < 20) for stamp in range(9, 72)]
        self.assertEqual(installed_startup.cadence_state(10.5, 70.5, transition), (False, True))

    def test_switching_back_and_forth_is_not_a_single_transition(self):
        states = [(stamp, stamp < 20 or 30 <= stamp < 40) for stamp in range(9, 72)]
        self.assertIsNone(installed_startup.cadence_state(10.5, 70.5, states))

    def test_foreground_return_and_a_late_background_transition_are_excluded(self):
        foreground_return = [(stamp, stamp >= 20) for stamp in range(9, 72)]
        late_background = [(stamp, stamp < 68) for stamp in range(9, 72)]
        self.assertIsNone(installed_startup.cadence_state(10.5, 70.5, foreground_return))
        self.assertIsNone(installed_startup.cadence_state(10.5, 70.5, late_background))

    def test_missing_observations_do_not_establish_a_stable_interval(self):
        states = [(stamp, False) for stamp in range(9, 71) if not 20 <= stamp < 40]
        self.assertIsNone(installed_startup.cadence_state(10.5, 69.5, states))
        self.assertIsNone(installed_startup.cadence_state(10.5, 70.5, [(stamp, False) for stamp in range(9, 71)]))
