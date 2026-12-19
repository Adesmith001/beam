"""Validate store workflow inputs before starting signing or build jobs."""

import os
import re
import sys


def validate(values):
    version = values.get("VERSION", "")
    build_number = values.get("BUILD_NUMBER", "")
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("Store version must contain three numeric components, such as 1.0.0.")
    if not re.fullmatch(r"[1-9][0-9]*", build_number) or int(build_number) > 2_100_000_000:
        raise ValueError("Build number must be a positive integer no greater than 2100000000.")

    def enabled(name):
        value = values.get(name, "")
        if value not in ("true", "false"):
            raise ValueError(f"Invalid {name} option.")
        return value == "true"

    android = enabled("BUILD_ANDROID")
    ios = enabled("BUILD_IOS")
    upload_android = enabled("UPLOAD_ANDROID")
    upload_ios = enabled("UPLOAD_IOS")
    if not android and not ios:
        raise ValueError("Select at least one platform to build.")
    if upload_android and not android:
        raise ValueError("Google Play upload requires the Android build.")
    if upload_ios and not ios:
        raise ValueError("TestFlight upload requires the iOS build.")


if __name__ == "__main__":
    try:
        validate(os.environ)
    except ValueError as error:
        print(error, file=sys.stderr)
        sys.exit(1)
