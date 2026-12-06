"""Tiny demo module for the CI pipeline: turns text into URL-friendly slugs."""

import argparse
import re
import unicodedata

__version__ = "1.0.0"


def slugify(text: str, separator: str = "-") -> str:
    """Return a lowercase ASCII slug, e.g. 'Hello, GitLab CI!' -> 'hello-gitlab-ci'."""
    ascii_text = unicodedata.normalize("NFKD", text).encode("ascii", "ignore").decode()
    return separator.join(re.findall(r"[a-z0-9]+", ascii_text.lower()))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="demo-app", description="Turn text into a URL slug.")
    parser.add_argument("text", nargs="+", help="text to slugify")
    parser.add_argument("--separator", default="-", help="word separator (default: -)")
    parser.add_argument("--version", action="version", version=f"%(prog)s {__version__}")
    args = parser.parse_args(argv)
    print(slugify(" ".join(args.text), args.separator))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
