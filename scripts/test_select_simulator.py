import unittest

from select_simulator import select


def phone(identifier, state="Shutdown"):
    return {"udid": identifier, "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-18", "state": state}


class SelectionTests(unittest.TestCase):
    def test_prefer_booted_then_newest_ios_iphone(self):
        devices = {
            "com.apple.CoreSimulator.SimRuntime.iOS-26-5": [phone("old", "Booted")],
            "com.apple.CoreSimulator.SimRuntime.iOS-27-1": [phone("ready", "Booted")],
            "com.apple.CoreSimulator.SimRuntime.iOS-27-10": [phone("new")],
            "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [phone("other")],
        }
        self.assertEqual(select(devices), "ready")
        devices["com.apple.CoreSimulator.SimRuntime.iOS-27-1"][0]["state"] = "Shutdown"
        self.assertEqual(select(devices), "new")

    def test_no_suitable_iphone(self):
        self.assertIsNone(select({
            "com.apple.CoreSimulator.SimRuntime.iOS-27-0": [dict(phone("pad"), deviceTypeIdentifier="com.apple.CoreSimulator.SimDeviceType.iPad")],
            "com.apple.CoreSimulator.SimRuntime.tvOS-27-1": [phone("wrong")],
        }))
