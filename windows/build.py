#!/usr/bin/env python3
"""Builds dist/HappVPN-Windows.zip: the Happ VPN 2.0 Windows app (windows/app) + official sing-box.exe.

Usage: python3 windows/build.py   (needs Go; downloads sing-box once into windows/.cache)
No servers ship with it: the user adds their own links. crypt5 keys are copied in at build time.
"""
import io, os, shutil, subprocess, urllib.request, zipfile

VERSION = "1.13.1"  # same engine as android/build-libbox.sh
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APP = os.path.join(ROOT, "windows/app")
CACHE = os.path.join(ROOT, "windows/.cache")
OUT = os.path.join(ROOT, "dist/HappVPN-Windows.zip")

README = """Happ VPN 2.0 - Windows

1. Bu klasörü bir yere çıkarın (zip içinden çalıştırmayın). / Bu bukjany zipden çykaryň.
2. HappVPN.exe'yi açın, yönetici izni sorulunca "Evet" deyin. / HappVPN.exe açyň, "Hawa" basyň.
3. Abonelik (Happ) linkini yapıştırıp "Goş / Ekle" basın, sonra büyük düğmeye basın.

HappVPN.exe ve sing-box.exe aynı klasörde kalmalı.
Windows SmartScreen uyarırsa: "Ek bilgi" -> "Yine de çalıştır".
"""


def sing_box_exe():
    os.makedirs(CACHE, exist_ok=True)
    exe = os.path.join(CACHE, f"sing-box-{VERSION}.exe")
    if not os.path.exists(exe):
        url = (f"https://github.com/SagerNet/sing-box/releases/download/v{VERSION}/"
               f"sing-box-{VERSION}-windows-amd64.zip")
        print("downloading", url)
        data = urllib.request.urlopen(url, timeout=120).read()
        with zipfile.ZipFile(io.BytesIO(data)) as z:
            member = next(m for m in z.namelist() if m.endswith("/sing-box.exe"))
            with open(exe, "wb") as f:
                f.write(z.read(member))
    return exe


def main():
    assets = os.path.join(APP, "assets")
    os.makedirs(assets, exist_ok=True)
    shutil.copy(os.path.join(ROOT, "Scripts/crypt5-keys.json"), assets)
    subprocess.run(["go", "test", "./..."], cwd=APP, check=True)
    exe = os.path.join(CACHE, "HappVPN.exe")
    env = dict(os.environ, GOOS="windows", GOARCH="amd64", CGO_ENABLED="0")
    # Manifest: Windows asks for admin rights itself (TUN needs them) and uses modern DPI/visual styles.
    subprocess.run(["go", "run", "github.com/tc-hib/go-winres@v0.3.3", "simply", "--arch", "amd64",
                    "--manifest", "gui", "--admin", "--product-name", "Happ VPN 2.0",
                    "--file-description", "Happ VPN 2.0", "--out", "rsrc"], cwd=APP, check=True)
    subprocess.run(["go", "build", "-trimpath", "-ldflags", "-s -w -H windowsgui", "-o", exe, "."],
                   cwd=APP, env=env, check=True)
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    with zipfile.ZipFile(OUT, "w", zipfile.ZIP_DEFLATED) as z:
        z.write(exe, "HappVPN/HappVPN.exe")
        z.write(sing_box_exe(), "HappVPN/sing-box.exe")
        z.writestr("HappVPN/OKU.txt", README.replace("\n", "\r\n"))
    print(OUT)


if __name__ == "__main__":
    main()
