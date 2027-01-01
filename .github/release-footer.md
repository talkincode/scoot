---

### Install

```sh
curl -fsSL https://raw.githubusercontent.com/talkincode/scoot/main/install.sh | sh
```

macOS (Homebrew):

```sh
brew install talkincode/tap/scoot
```

On Debian and Ubuntu, use the Linux archive for your architecture. Choose
`linux-amd64` for amd64, `linux-arm64` for arm64 or `linux-armv7` for armhf.
Download the matching `.sha256` file and check it with `sha256sum -c` before
extracting the archive.

### Build flavor

All archives include a stripped `ReleaseSmall` binary. Linux builds are statically linked and limited to 1,000,000 bytes. macOS builds use the system libraries.
