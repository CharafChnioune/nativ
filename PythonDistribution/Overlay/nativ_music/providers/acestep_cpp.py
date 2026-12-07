from .local import LocalMusicProvider


class ACEStepCppProvider(LocalMusicProvider):
    """ACE-Step 1.5 XL through acestep.cpp (ggml on Metal): no Python ML stack and no HTTP service."""
