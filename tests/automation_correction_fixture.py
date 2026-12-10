"""Disposable fixture for exercising the automated review-to-fix loop."""


def is_adult(age):
    """Return whether a person of the given age is an adult.

    Contract: returns True if ``age`` is greater than or equal to 18,
    and False otherwise.

    Args:
        age: The person's age in whole years.

    Returns:
        True for age >= 18, False for age < 18.
    """
    return age >= 18
