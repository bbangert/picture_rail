# Distribution hold

No public distribution is cleared. Keep test firmware, raw Buildroot legal-info,
system archives, caches and owner directories offline. Do not create a public
tag until a reviewer has inspected the exact tree GitHub will archive.

| Component | Evidence and outstanding work |
| --- | --- |
| FRAME156 | Existing legal-info README reports missing Buildroot source, custom toolchain license and host LLVM CMake license. Reconcile the Nerves 15.3.1 packages with Buildroot's separately pinned 15.3.0 toolchains. Audit the provenance of the stock-derived DTS. |
| PF1007L | Collect the final legal-info and review all warnings. Include U-Boot source for any separately distributed installer. |
| Radios | The RK915 and Radxa archives include firmware. Run the driver source filter, include the original notices, system patches and recipes, rebuild both drivers from the filtered tar files and verify the resulting modules. Radxa debian/copyright identifies src as GPL-2 and packaging separately. |
| Application | No top-level first-party license found. Owner must determine terms. Audit Emerge's native artifacts and their dependencies separately from its Apache license. Retain YuNet and GAIC weight notices and both font OFL files. |
| Final sources | Include exact kernel, modules, covered userland, Buildroot, toolchain material, runtime sources, configs, patches and build scripts. Match source hashes to every release asset. Review the actual source archives and rebuild in a clean environment. |

Run `python3 scripts/driver_sources.py ~/.nerves/dl /new/private/directory`.
The output contains driver sources for review only. It is incomplete without
the rest of the corresponding sources and the verified rebuild.

## Local driver rebuild evidence

Run `scripts/rebuild-drivers FILTERED FRAME_BUILDROOT_OUTPUT PF_BUILDROOT_OUTPUT`
after sourcing `scripts/ota-env.sh`. The reviewed filtered tar SHA-256 values are
`07a85560f5c64f29d4de00c7fa81b08752618385fa4ad7eef75be1c83d70ec1e`
for RK915 and `d24cc5194bec247e605e616262e54c3ff4477f997cc75d262bdbd636ec052e8b`
for AIC. Both rebuilt against the local development kernel trees with vendor
compiler warnings. This does not establish matching release module hashes.
