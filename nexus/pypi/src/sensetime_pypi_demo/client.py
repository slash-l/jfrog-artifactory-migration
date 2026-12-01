import requests


def get_requests_version() -> str:
    return requests.__version__
