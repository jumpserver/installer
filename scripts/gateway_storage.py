"""Select the existing EE gateway storage without moving a live bind mount."""
from pathlib import Path
import sys


def gateway_dir(parent):
    current, legacy = (Path(parent)/name for name in ("jumpgate", "jumpwaf"))
    for path in (current, legacy):
        if path.is_symlink() or (path.exists() and not path.is_dir()):
            raise ValueError(f"unsafe JumpGate directory: {path}")
    if current.exists() and legacy.exists():
        raise ValueError(f"both {current} and {legacy} exist; reconcile them before upgrading")
    return legacy if legacy.exists() else current


if __name__ == "__main__":
    try:
        print(gateway_dir(sys.argv[1]).name)
    except (OSError, ValueError) as exc:
        sys.exit(str(exc))
