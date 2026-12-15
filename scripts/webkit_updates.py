"""Pin Sparkle, embed it in the WebKit build and prepare signed GitHub assets."""
import hashlib
from pathlib import Path
import plistlib
import subprocess
import sys
from xml.etree import ElementTree as XML

ROOT = Path(__file__).resolve().parents[1]
VERSION = "2.11.0"
HASH = "34940e60a4f8a0b1c3bcbb8a6ecc15a0708b55d0b667e9a3bfc732df354bb89e"
ACCOUNT = "app.orvlet.desktop.WebKit.updates"
PUBLIC = "KeBtgC+m0VAIOzS0cZnc/kcy1yVFT8rbF2IEyB4s9sE="
RELEASES = "https://github.com/CLaSLoVe/Calm-Agent/releases"
FEED = "Ferrila-WebKit.xml"
CACHE = ROOT / ".local/dependencies"
SPARKLE = CACHE / ("sparkle-" + VERSION)


def run(*command):
    subprocess.run(command, check=True)


def prepare():
    CACHE.mkdir(parents=True, exist_ok=True)
    archive = CACHE / f"Sparkle-{VERSION}.tar.xz"
    if not archive.exists():
        tmp = archive.with_suffix(".part")
        run("curl", "--retry", "2", "--max-time", "150", "-fLsS", "--proto", "=https",
            f"https://github.com/sparkle-project/Sparkle/releases/download/{VERSION}/{archive.name}",
            "-o", tmp)
        if hashlib.sha256(tmp.read_bytes()).hexdigest() != HASH:
            raise SystemExit("Unexpected Sparkle download")
        tmp.replace(archive)
    if hashlib.sha256(archive.read_bytes()).hexdigest() != HASH:
        raise SystemExit("Sparkle archive checksum failed")
    SPARKLE.mkdir(exist_ok=True)
    run("tar", "-xf", archive, "-C", SPARKLE, "./Sparkle.framework", "./bin", "./LICENSE")
    run("codesign", "--verify", "--strict", "--deep", SPARKLE / "Sparkle.framework")


def next_build(minimum, previous):
    if not previous.is_file():
        return minimum
    prior = plistlib.loads(previous.read_bytes())
    if prior.get("CFBundleIdentifier") != "app.orvlet.desktop":
        raise ValueError("Unexpected product at the WebKit release path")
    return max(minimum, int(prior["CFBundleVersion"]) + 1)


def embed(app, identity, entitlements, beta=""):
    bundle = app / "Contents"
    destination = bundle / "Frameworks/Sparkle.framework"
    run("ditto", SPARKLE / "Sparkle.framework", destination)
    run("ditto", SPARKLE / "LICENSE", bundle / "Resources/Sparkle-LICENSE.txt")
    info = bundle / "Info.plist"
    data = plistlib.loads(info.read_bytes())
    if data.get("CFBundleIdentifier") != "app.orvlet.desktop":
        raise ValueError("Expected the Ferrila WebKit app")
    if identity != "-":
        previous = ROOT / "dist/Ferrila-WebKit.app/Contents/Info.plist"
        data["CFBundleVersion"] = str(next_build(int(data["CFBundleVersion"]), previous))
    data.pop("FerrilaBetaNumber", None)
    if beta:
        if not beta.isascii() or not beta.isdigit() or int(beta) < 1:
            raise ValueError("Beta number must be a positive integer")
        data["FerrilaBetaNumber"] = int(beta)
    data.update(SUPublicEDKey=PUBLIC, SUFeedURL=f"{RELEASES}/latest/download/{FEED}",
                SUEnableInstallerLauncherService=True, SUEnableAutomaticChecks=False,
                SUAutomaticallyUpdate=False, SUVerifyUpdateBeforeExtraction=True,
                SURequireSignedFeed=True, SUShowReleaseNotes=False)
    info.write_bytes(plistlib.dumps(data))
    if identity != "-":
        inner = destination / "Versions/B"
        for component in ["XPCServices/Downloader.xpc", "XPCServices/Installer.xpc",
                          "Autoupdate", "Updater.app", "."]:
            run("codesign", "--force", "--options", "runtime", "--preserve-metadata=entitlements",
                "--sign", identity, inner / component if component != "." else destination)
        rights = plistlib.loads((ROOT / "Orvlet/Orvlet.entitlements").read_bytes())
        rights["com.apple.security.temporary-exception.mach-lookup.global-name"] = [
            data["CFBundleIdentifier"] + suffix for suffix in ("-spks", "-spki")]
        entitlements.write_bytes(plistlib.dumps(rights))


def package(app, folder):
    run("codesign", "--verify", "--deep", "--strict", app)
    data = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if data.get("SUPublicEDKey") != PUBLIC or data.get("SUFeedURL") != f"{RELEASES}/latest/download/{FEED}":
        raise SystemExit("Use the WebKit build with the configured public update key")
    signer = SPARKLE / "bin/sign_update"
    public = subprocess.check_output([SPARKLE / "bin/generate_keys", "--account", ACCOUNT, "-p"], text=True).strip()
    if public != PUBLIC:
        raise SystemExit("This release key does not match the updater")
    version, build = data["CFBundleShortVersionString"], data["CFBundleVersion"]
    beta = data.get("FerrilaBetaNumber")
    if beta is not None:
        if type(beta) is not int or beta < 1:
            raise ValueError("Invalid beta version")
        version += f"-beta.{beta}"
    folder.mkdir(parents=True, exist_ok=True)
    zipfile = folder / f"Ferrila-WebKit-{version}-{build}.zip"
    feed = folder / FEED
    if zipfile.exists() or feed.exists():
        raise SystemExit("Choose an empty output folder for this release")
    run("ditto", "-c", "-k", "--keepParent", "--sequesterRsrc", app, zipfile)
    signature = subprocess.check_output([signer, "--account", ACCOUNT, "-p", zipfile], text=True).strip()
    run(signer, "--account", ACCOUNT, "--verify", zipfile, signature)
    sparkle = "http://www.andymatuschak.org/xml-namespaces/sparkle"
    XML.register_namespace("sparkle", sparkle)
    rss = XML.Element("rss", version="2.0")
    channel = XML.SubElement(rss, "channel")
    XML.SubElement(channel, "title").text = "Ferrila WebKit"
    item = XML.SubElement(channel, "item")
    XML.SubElement(item, "title").text = "Ferrila " + version
    if beta:
        XML.SubElement(item, "{%s}channel" % sparkle).text = "beta"
    for tag, value in [("version", build), ("shortVersionString", version),
                       ("minimumSystemVersion", data["LSMinimumSystemVersion"])]:
        XML.SubElement(item, "{%s}%s" % (sparkle, tag)).text = value
    XML.SubElement(item, "enclosure", {"url": f"{RELEASES}/download/v{version}/{zipfile.name}",
        "type":"application/octet-stream", "length":str(zipfile.stat().st_size),
        "{%s}edSignature" % sparkle: signature})
    XML.indent(rss)
    XML.ElementTree(rss).write(feed, encoding="utf-8", xml_declaration=True)
    run(signer, "--account", ACCOUNT, feed)
    run(signer, "--account", ACCOUNT, "--verify", feed)
    kind = "GitHub pre-release only" if beta else "stable release"
    print(f"Verified local {kind} v{version} ({build})\n{zipfile}\n{feed}")


if __name__ == "__main__":
    command, *args = sys.argv[1:]
    if command == "prepare":
        prepare()
    elif command == "embed":
        embed(Path(args[0]), args[1], Path(args[2]), *args[3:])
    elif command == "package":
        prepare()
        package(ROOT / "dist/Ferrila-WebKit.app", Path(args[0]))
    else:
        raise SystemExit("Use prepare, embed or package")
