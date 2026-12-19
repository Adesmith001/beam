import unittest

from validate_store_inputs import validate


class StoreInputsTest(unittest.TestCase):
    def setUp(self):
        self.values = {
            "VERSION": "1.0.0",
            "BUILD_NUMBER": "42",
            "BUILD_ANDROID": "true",
            "BUILD_IOS": "true",
            "UPLOAD_ANDROID": "false",
            "UPLOAD_IOS": "false",
        }

    def test_independent_builds_and_uploads(self):
        for platform in ("ANDROID", "IOS"):
            values = dict(self.values, BUILD_ANDROID="false", BUILD_IOS="false")
            values[f"BUILD_{platform}"] = "true"
            values[f"UPLOAD_{platform}"] = "true"
            validate(values)

    def test_requires_selected_build_for_upload(self):
        for platform in ("ANDROID", "IOS"):
            values = dict(self.values)
            values[f"BUILD_{platform}"] = "false"
            values[f"UPLOAD_{platform}"] = "true"
            with self.assertRaises(ValueError):
                validate(values)

    def test_rejects_invalid_build_configuration(self):
        for key, value in (
            ("VERSION", "1.0"),
            ("VERSION", "1.0.0-beta"),
            ("BUILD_NUMBER", "0"),
            ("BUILD_NUMBER", "2100000001"),
            ("BUILD_NUMBER", "1.0"),
            ("BUILD_ANDROID", "yes"),
        ):
            with self.subTest(key=key, value=value):
                with self.assertRaises(ValueError):
                    validate(dict(self.values, **{key: value}))
        with self.assertRaises(ValueError):
            validate(dict(self.values, BUILD_ANDROID="false", BUILD_IOS="false"))


if __name__ == "__main__":
    unittest.main()
