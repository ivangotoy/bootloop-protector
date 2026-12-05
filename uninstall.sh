# Bootloop Protector - uninstall
# Removes the data folder. A rescue waiting for Restore is not undone on purpose:
# what it switched off broke the boot, and without this module nothing would catch
# that again. Restore first (Action button or WebUI), then uninstall.
# BP_ROOT is empty on the device; it only exists to test the logic off-device.
rm -rf "${BP_ROOT:-}/data/adb/bootloop-protector"
exit 0
