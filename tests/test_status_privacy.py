"""The status app should never solicit or send a second API credential."""
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]


class StatusPrivacyTests(unittest.TestCase):
    def test_no_manual_gateway_queries_or_stored_portal_in_the_app(self):
        paths = sorted(ROOT.glob("*.swift")) + [ROOT / "build.sh", ROOT / "test.sh"]
        for path in paths:
            source = path.read_text()
            for marker in ("QuotaGateway", "quotaGatewayDashboard", "/v1/usage",
                           "Company gateway", "公司网关", "Gateway API key"):
                with self.subTest(file=path.name, term=marker):
                    self.assertFalse(marker.casefold() in source.casefold(),
                                     f"Obsolete portal or key entry in {path.name}: {marker}")


if __name__ == "__main__":
    unittest.main()
