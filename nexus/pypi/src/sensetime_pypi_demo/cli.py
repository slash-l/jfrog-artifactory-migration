from .client import get_requests_version


def main() -> None:
    version = get_requests_version()
    print(f"requests version: {version}")
