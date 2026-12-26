# Security Policy

## Supported versions

| Version | Supported |
| ------- | --------- |
| Latest release (full and tiny ept) | Yes |
| Nightly builds | Yes, fixes land here first |
| Older releases | No, `ept install ept` (or `ept update`) updates to the latest |

## What is in scope

- ept and tiny ept: anything that lets a repository, a download, or a crafted package list do more than it should such as write outside the paths it installs, crash ept in a way that damages the system, or get a damaged file installed without ept noticing.
- The package builder (`server/build.sh`, `server/eptrepo`, the sandboxes): anything that lets a recipe, a project's code, or its build output run code outside its sandbox, read or change what it should not, or publish files for another package.
- The repository at ept-repo.com: a package that is malicious or not what its recipe says.

### Known limitations (not vulnerabilities)

- ELKS has no TLS, so ept downloads over plain HTTP. Its MD5 checks catch damaged downloads but not tampering by someone who can change the traffic. Anyone on the network path can replace a package and its checksum together. This is documented in the README.
- Every repository listed in `/etc/ept.cfg` can install and replace any file. Only add repositories you trust.
- A package's own project can publish a bad build of that package. The builder keeps it from affecting anything else, and recipe review is what helps keeps such projects out.

## Reporting a vulnerability

Please report it privately through GitHub with the repository's 'Security' tab -> 'Report a vulnerability'. Don't open a public issue for it.

Please don't test against ept-repo.com, as the builder and its tests run fine locally (see the README).

EPT is my hobby project maintained in spare time, so my replies are usually within a few days. You'll hear whether the report is accepted, and accepted issues are fixed on `main` first, then released. Credit in the release notes is yours if you want it.
