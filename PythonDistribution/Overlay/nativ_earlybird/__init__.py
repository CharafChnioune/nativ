"""Amsi's MLX port of Earlybird-29M for local English speech recognition."""

from .model import Earlybird
from .stream import Update

__all__ = ["Earlybird", "Update"]
