# Experimental RADV-Xclipse integration

This experimental build adds a fourth selectable Vulkan driver, RADV-Xclipse, alongside
System, Turnip and PanVK. It is exposed only when Android reports `Build.SOC_MODEL` as
`s5e8855` and the APK contains `libvulkan_radeon.so`.

The pinned source archive is stored at `vendor/radv-xclipse-1.9.5.zip`. The Android CI
workflow builds it with the Android NDK, `NO_PGO=1`, and packages the resulting
`vulkan.radeon.so` as `libvulkan_radeon.so`. The Vulkan shim checks both
`VK_DRIVER_ID_MESA_RADV` and Samsung vendor ID `0x144d` before allowing device creation,
so a failed custom-driver load cannot silently fall back to the Samsung system ICD while
claiming RADV was selected.

This is an experimental integration, not a claim that the Xclipse 540 is fully supported.
A successful APK build does not prove that the device kernel's SGPU DRM ioctls, memory
management, synchronization, display presentation, or firmware are compatible. Keep the
System driver available as a recovery option and test RADV-Xclipse only after installing
an APK built from this branch.
