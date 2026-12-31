"""Tests for the Git-owned custom components, run in a real Home Assistant core.

From apps/home-assistant, with Python 3.14 and the pytest-homeassistant release of the image's HA
version (2026.12.4; pytest-homeassistant-custom-component stopped at 2026.10.4), plus the
requirements of webostv and of ssdp, which webostv depends on since 2026.12:

    pip install pytest-homeassistant==2026.12.4 aiowebostv==2.0.3 async-upnp-client==0.49.0
    python -m pytest tests

The plugin loads itself (its pytest11 entry point); respx's own plugin is disabled (pytest.ini).
"""

import pytest

# Import ours first: HA later puts the plugin's own testing_config (which has a custom_components
# package) in front of sys.path, and the loader imports whichever `custom_components` is cached.
import custom_components.webostv_keyboard  # noqa: F401


@pytest.fixture(autouse=True)
def auto_enable_custom_integrations(enable_custom_integrations):
    """Load custom_components/ from this directory."""
    return
