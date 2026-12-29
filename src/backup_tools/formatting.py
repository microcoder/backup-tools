"""Human-readable formatting helpers for summaries and logs."""

from __future__ import annotations


def format_bytes(size: int) -> str:
    """Format a byte count with binary units and adaptive precision."""

    value = max(0, int(size))
    if value < 1024:
        return f"{value} bytes"
    for unit, scale in (("GiB", 1024 ** 3), ("MiB", 1024 ** 2), ("KiB", 1024)):
        if value >= scale:
            break
    if value < scale * 10:
        digits = 2
    elif value < scale * 100:
        digits = 1
    else:
        digits = 0
    factor = 10 ** digits
    rounded = (value * factor + scale // 2) // scale
    if digits == 0:
        return f"{rounded} {unit}"
    whole, fraction = divmod(rounded, factor)
    return f"{whole}.{fraction:0{digits}d} {unit}"


def format_size(size: int) -> str:
    """Format a byte count for a summary, keeping exact bytes when scaled."""

    value = max(0, int(size))
    if value < 1024:
        return f"{value} bytes"
    return f"{format_bytes(value)} ({value} bytes)"


def format_duration(elapsed: float) -> str:
    """Format elapsed seconds using second, minute, and hour components."""

    total = max(0, int(elapsed))
    if total < 60:
        return f"{total}s"
    if total < 3600:
        minutes, seconds = divmod(total, 60)
        return f"{minutes}m {seconds}s"
    hours, remainder = divmod(total, 3600)
    minutes, seconds = divmod(remainder, 60)
    return f"{hours}h {minutes}m {seconds}s"
