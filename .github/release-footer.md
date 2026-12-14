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

All prebuilt archives are stripped **`ReleaseSmall`** pure-static single binaries under 1 MiB with zero runtime dependencies.
