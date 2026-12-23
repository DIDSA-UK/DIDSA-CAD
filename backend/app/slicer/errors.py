"""The slicer API's one error shape: `{detail: {code, message, field}}`, with a message a person can read."""

from fastapi import HTTPException

_STATUS = {
    "not_installed": 503,
    "queue_full": 503,
    "unknown_printer": 404,
    "unknown_filament": 404,
    "unknown_quality": 404,
    "unknown_job": 404,
    "model_expired": 404,
    "not_ready": 409,
    "too_large": 413,
}  # everything else is a request that can be put right: 422


class SlicerError(Exception):
    def __init__(self, code: str, message: str, field: str | None = None):
        super().__init__(message)
        self.code, self.message, self.field = code, message, field

    def body(self) -> dict:
        return {"code": self.code, "message": self.message, "field": self.field}

    def http(self) -> HTTPException:
        return HTTPException(status_code=_STATUS.get(self.code, 422), detail=self.body())
