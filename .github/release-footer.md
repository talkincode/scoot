---

### Install

```sh
curl -fsSL https://raw.githubusercontent.com/talkincode/scoot/main/install.sh | sh
```

macOS (Homebrew):

```sh
brew install talkincode/tap/scoot
```

Debian/Ubuntu (apt, amd64/arm64/armhf):

```sh
curl -fsSL https://talkincode.github.io/apt-tap/pubkey.gpg | sudo gpg --dearmor -o /usr/share/keyrings/talkincode-apt-tap.gpg
echo "deb [signed-by=/usr/share/keyrings/talkincode-apt-tap.gpg] https://talkincode.github.io/apt-tap stable main" | sudo tee /etc/apt/sources.list.d/talkincode-apt-tap.list
sudo apt update && sudo apt install scoot
```

### Build flavor

All archives include a stripped `ReleaseSmall` binary. Linux builds are statically linked and limited to 1,000,000 bytes. macOS builds use the system libraries.
