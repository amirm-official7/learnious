import unittest

from temperature import ABSOLUTE_ZERO_C, celsius_to_fahrenheit


class CelsiusToFahrenheitTests(unittest.TestCase):
    def test_normal_values(self):
        self.assertAlmostEqual(celsius_to_fahrenheit(0), 32)
        self.assertAlmostEqual(celsius_to_fahrenheit(100), 212)
        self.assertAlmostEqual(celsius_to_fahrenheit(37), 98.6)
        self.assertAlmostEqual(celsius_to_fahrenheit(21.5), 70.7)

    def test_negative_values(self):
        self.assertAlmostEqual(celsius_to_fahrenheit(-40), -40)
        self.assertAlmostEqual(celsius_to_fahrenheit(-10), 14)
        self.assertAlmostEqual(celsius_to_fahrenheit(-0.5), 31.1)

    def test_boundary_values(self):
        self.assertAlmostEqual(celsius_to_fahrenheit(ABSOLUTE_ZERO_C), -459.67)
        self.assertAlmostEqual(celsius_to_fahrenheit(1e6), 1800032)
        self.assertEqual(celsius_to_fahrenheit(-0.0), 32)

    def test_below_absolute_zero_rejected(self):
        with self.assertRaises(ValueError):
            celsius_to_fahrenheit(-273.16)

    def test_nan_rejected(self):
        with self.assertRaises(ValueError):
            celsius_to_fahrenheit(float("nan"))

    def test_invalid_types_rejected(self):
        for bad in ("10", None, True):
            with self.assertRaises(TypeError):
                celsius_to_fahrenheit(bad)


if __name__ == "__main__":
    unittest.main()
