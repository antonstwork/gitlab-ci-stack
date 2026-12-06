import pytest

from demo_app import main, slugify


@pytest.mark.parametrize(
    ("text", "expected"),
    [
        ("Hello World", "hello-world"),
        ("  Hello,   GitLab CI!  ", "hello-gitlab-ci"),
        ("Crème brûlée", "creme-brulee"),
        ("Release v19.6.2", "release-v19-6-2"),
        ("", ""),
    ],
)
def test_slugify(text, expected):
    assert slugify(text) == expected


def test_custom_separator():
    assert slugify("a b c", separator="_") == "a_b_c"


def test_cli_prints_slug(capsys):
    assert main(["Hello", "GitLab"]) == 0
    assert capsys.readouterr().out == "hello-gitlab\n"
