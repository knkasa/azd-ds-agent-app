"""Public error vocabulary; never expose SDK exception messages or request bodies."""

from azure.core.exceptions import (
    ClientAuthenticationError,
    ServiceRequestError,
    ServiceResponseError,
)
from httpx2 import RequestError, TimeoutException
from openai import APIConnectionError, APITimeoutError


class BackendError(Exception):
    def __init__(self, status_code: int, code: str, message: str) -> None:
        super().__init__(message)
        self.status_code = status_code
        self.code = code
        self.message = message


def configuration_error() -> BackendError:
    return BackendError(503, "configuration_unavailable", "Backend configuration is unavailable.")


def upstream_failure() -> BackendError:
    return BackendError(
        502, "upstream_failure", "The upstream service could not provide an answer."
    )


def upstream_status_code(error: Exception) -> int | None:
    status = getattr(error, "status_code", None)
    if type(status) is not int:
        status = getattr(getattr(error, "response", None), "status_code", None)
    return status if type(status) is int else None


def translate_upstream_error(error: Exception) -> BackendError:
    if isinstance(error, BackendError):
        return error
    status = upstream_status_code(error)
    if status == 429:
        return BackendError(
            503, "upstream_throttled", "An upstream service is busy. Please try again shortly."
        )
    if isinstance(error, (APITimeoutError, TimeoutError, TimeoutException)) or status in (408, 504):
        return BackendError(504, "upstream_timeout", "The upstream service timed out.")
    if isinstance(
        error,
        (
            APIConnectionError,
            ClientAuthenticationError,
            ServiceRequestError,
            ServiceResponseError,
            RequestError,
        ),
    ) or status in (401, 403, 429, 503):
        return BackendError(503, "service_unavailable", "The upstream service is unavailable.")
    return upstream_failure()
