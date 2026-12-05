#!/bin/zsh
set -euo pipefail
PROJECT_DIRECTORY="${0:A:h}"
python3 "${PROJECT_DIRECTORY}/ThirdParty/FFmpeg/check-updates.py"
