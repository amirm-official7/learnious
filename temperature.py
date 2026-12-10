"""Temperature conversion utilities."""

ABSOLUTE_ZERO_C = -273.15


def celsius_to_fahrenheit(celsius: float) -> float:
    """Convert a temperature from degrees Celsius to degrees Fahrenheit.

    Raises:
        TypeError: if ``celsius`` is not a real number (bools are rejected).
        ValueError: if ``celsius`` is NaN or below absolute zero (-273.15 C).
    """
    if isinstance(celsius, bool) or not isinstance(celsius, (int, float)):
        raise TypeError("celsius must be a real number")
    if celsius != celsius:
        raise ValueError("celsius must not be NaN")
    if celsius < ABSOLUTE_ZERO_C:
        raise ValueError("temperature is below absolute zero")
    return celsius * 9 / 5 + 32
