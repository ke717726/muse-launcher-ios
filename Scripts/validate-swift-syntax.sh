#!/bin/sh
# Static validation for MuseLauncher 1.5.8 (69). No iOS SDK required for
# the structured checks; the default mode additionally parses every Swift
# source with swiftc when available.
#
# Modes:
#   validate-swift-syntax.sh
#       Structured metadata checks + Swift syntax parse (needs swiftc).
#   validate-swift-syntax.sh --structured [repo-root]
#       Structured checks only (python3 stdlib): Info.plist / privacy
#       manifest exact category<->reason pairing / InfoPlist.strings
#       parsing / project.yml + codemagic.yaml exact values / 59-file
#       manifest vs actual tree / icon PNG / Localization.swift key
#       completeness / required-reason API symbol scan / workflow
#       action SHA pins / script exec bits. This replaces the old
#       grep-substring guards, which passed on mis-paired privacy
#       reasons, keys mentioned in comments, or unparseable strings.
#   validate-swift-syntax.sh --selftest [repo-root]
#       Runnable pure-logic suite (python3 + node --check on
#       extracted JS literals + bundle host-dispatch run).
#       Mirrors the #if DEBUG PureLogicSelfTests in
#       WorkflowEngine.swift; the MuseLauncherTests XCTest suite
#       (Tests/, 59-file manifest) runs in CI's macOS job.
#   validate-swift-syntax.sh --ipa PATH [--expect-commit SHA]
#       Deep IPA checks: one .app, bundled plist/document types/icon
#       name, privacy pairing, parseable localized strings, Assets.car,
#       thin arm64 Mach-O (fat binaries rejected) with LC_BUILD_VERSION
#       min iOS 17.0, no provisioning profile / zip traversal / symlink
#       entries, and the MuseLauncherSourceCommit stamp when expected.
#   validate-swift-syntax.sh --pbx PATH [repo-root]
#       Generated-project checks: PrivacyInfo/Assets and the
#       en.lproj/zh-Hans.lproj directory resources (or the variant
#       group XcodeGen derives from them) really in Copy Bundle
#       Resources, every Swift file in Sources phase, knownRegions
#       exactly {en, zh-Hans}, pinned build settings.
#   validate-swift-syntax.sh --build-settings PATH
#       `xcodebuild -showBuildSettings` output checks (resolved values,
#       not just project.yml declarations).
#
# MuseLauncherTests (Tests/) is the unit-test target; these static
# checks plus xcodebuild test plus the Release compile are the CI
# gate. They do not prove iOS 17 runtime behaviour -- see README.
set -eu
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
MODE="${1:-all}"
case "$MODE" in
  all|--structured|--selftest|--ipa|--pbx|--build-settings) ;;
  -h|--help)
    sed -n '2,40p' "$0"
    exit 0 ;;
  *)
    echo "error: unknown mode $MODE (see --help)" >&2
    exit 2 ;;
esac
command -v python3 >/dev/null 2>&1 || { echo "error: python3 required" >&2; exit 2; }
if [ "$MODE" != "all" ]; then
  shift
  exec python3 - "$MODE" "$ROOT" "$@" <<'PY'
import collections, json, os, plistlib, re, struct, sys, zipfile
from pathlib import Path

MODE, DEFAULT_ROOT = sys.argv[1], Path(sys.argv[2])
ARGS = sys.argv[3:]
VERSION, BUILD, BUNDLE = "1.5.8", "69", "com.misskey24.muselauncher"
USAGE_KEYS = ["NSCameraUsageDescription", "NSMicrophoneUsageDescription",
              "NSPhotoLibraryUsageDescription",
              "NSPhotoLibraryAddUsageDescription",
              "NSFaceIDUsageDescription"]
PRIVACY = {
    "NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1"],
    "NSPrivacyAccessedAPICategoryFileTimestamp": ["C617.1"],
    "NSPrivacyAccessedAPICategoryDiskSpace": ["E174.1"],
}

def fail(msg):
    raise SystemExit(f"error: {msg}")

def check(cond, msg):
    if not cond:
        fail(msg)

# ---------- old-style .strings parsing (source text or bundled binary) --
def parse_strings(data, label):
    if data[:6] == b"bplist":
        try:
            obj = plistlib.loads(data)
        except Exception as exc:
            fail(f"{label}: binary strings plist does not parse: {exc}")
        check(isinstance(obj, dict), f"{label}: strings plist is not a dict")
        return obj
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        # Xcode may compile strings to UTF-16 text in some configs.
        try:
            text = data.decode("utf-16")
        except UnicodeDecodeError as exc:
            fail(f"{label}: strings file is neither UTF-8 nor UTF-16: {exc}")
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    text = re.sub(r"//[^\n]*", "", text)
    out, pos = {}, 0
    token = re.compile(r'\s*"((?:\\.|[^"\\])*)"\s*=\s*"((?:\\.|[^"\\])*)"\s*;')
    while pos < len(text):
        if text[pos:].strip() == "":
            break
        m = token.match(text, pos)
        check(m, f"{label}: unparseable .strings content near {text[pos:pos+60]!r}")
        key = bytes(m.group(1), "utf-8").decode("unicode_escape")
        val = m.group(2).replace('\\"', '"').replace("\\\\", "\\")
        check(key not in out, f"{label}: duplicate key {key}")
        out[key] = val
        pos = m.end()
    return out

def check_strings_pair(en, zh, label):
    expected = {"CFBundleDisplayName", *USAGE_KEYS}
    for name, table in (("en", en), ("zh-Hans", zh)):
        check(set(table) == expected,
              f"{label} {name}.lproj keys {sorted(table)} != {sorted(expected)}")
        for k, v in table.items():
            check(isinstance(v, str) and v.strip(), f"{label} {name} {k} is empty")
    for k in USAGE_KEYS:
        check(en[k] != zh[k], f"{label} {k} identical in en and zh-Hans")
        check(any("\u4e00" <= c <= "\u9fff" for c in zh[k]),
              f"{label} zh-Hans {k} contains no Chinese text")

def check_privacy(data, label):
    try:
        obj = plistlib.loads(data)
    except Exception as exc:
        fail(f"{label}: PrivacyInfo.xcprivacy does not parse: {exc}")
    check(obj.get("NSPrivacyTracking") is False, f"{label}: NSPrivacyTracking must be false")
    check(obj.get("NSPrivacyTrackingDomains") == [], f"{label}: tracking domains must be empty")
    check(obj.get("NSPrivacyCollectedDataTypes") == [], f"{label}: collected data must be empty")
    entries = obj.get("NSPrivacyAccessedAPITypes")
    check(isinstance(entries, list), f"{label}: NSPrivacyAccessedAPITypes missing")
    got = {}
    for e in entries:
        check(set(e) == {"NSPrivacyAccessedAPIType", "NSPrivacyAccessedAPITypeReasons"},
              f"{label}: privacy entry has unexpected keys {sorted(e)}")
        cat = e["NSPrivacyAccessedAPIType"]
        check(cat not in got, f"{label}: duplicate privacy category {cat}")
        reasons = e["NSPrivacyAccessedAPITypeReasons"]
        check(isinstance(reasons, list) and len(reasons) == len(set(reasons)),
              f"{label}: {cat} reasons not a unique list")
        got[cat] = reasons
    check(got == PRIVACY,
          f"{label}: privacy category/reason pairing {got} != expected {PRIVACY} "
          "(exact pairing; 85F4.1 display-disk-space must not return)")

def check_document_types(info, label):
    docs = info.get("CFBundleDocumentTypes")
    check(isinstance(docs, list) and len(docs) == 1,
          f"{label}: CFBundleDocumentTypes must have exactly one entry")
    doc = docs[0]
    check(doc.get("LSItemContentTypes") == ["com.misskey24.musecred"],
          f"{label}: document LSItemContentTypes != [com.misskey24.musecred]")
    check(doc.get("CFBundleTypeExtensions") == ["musecred"],
          f"{label}: document extensions != [musecred]")
    check(doc.get("CFBundleTypeRole") == "Viewer", f"{label}: document role != Viewer")
    check(doc.get("LSHandlerRank") == "Owner", f"{label}: document handler rank != Owner")
    ut = info.get("UTExportedTypeDeclarations")
    check(isinstance(ut, list) and len(ut) == 1,
          f"{label}: UTExportedTypeDeclarations must have exactly one entry")
    check(ut[0].get("UTTypeIdentifier") == "com.misskey24.musecred",
          f"{label}: UTTypeIdentifier mismatch")
    check(ut[0].get("UTTypeConformsTo") == ["public.data"],
          f"{label}: UTTypeConformsTo != [public.data]")
    check(ut[0].get("UTTypeTagSpecification", {}).get("public.filename-extension") == ["musecred"],
          f"{label}: UTType filename extension != [musecred]")

def check_info_common(info, label):
    for k in USAGE_KEYS:
        check(isinstance(info.get(k), str) and info[k].strip(),
              f"{label}: Info.plist {k} missing/empty")
    extra_usage = sorted(k for k in info if k.startswith("NS") and k.endswith("UsageDescription")
                         and k not in USAGE_KEYS)
    check(not extra_usage, f"{label}: undeclared usage descriptions {extra_usage}")
    ats = info.get("NSAppTransportSecurity", {})
    check(ats.get("NSAllowsArbitraryLoads") is False
          and ats.get("NSAllowsArbitraryLoadsInWebContent") is False,
          f"{label}: ATS arbitrary loads must stay disabled")
    check(info.get("CFBundleLocalizations") == ["en", "zh-Hans"],
          f"{label}: CFBundleLocalizations != [en, zh-Hans]")
    check(info.get("UIRequiredDeviceCapabilities") == ["arm64"],
          f"{label}: UIRequiredDeviceCapabilities != [arm64]")
    check(info.get("ITSAppUsesNonExemptEncryption") is False,
          f"{label}: ITSAppUsesNonExemptEncryption must be false")
    check(info.get("UIFileSharingEnabled") is True
          and info.get("LSSupportsOpeningDocumentsInPlace") is True,
          f"{label}: document sharing flags must stay true")
    check(info.get("UIApplicationSceneManifest", {}).get(
        "UIApplicationSupportsMultipleScenes") is False,
        f"{label}: multiple scenes must stay disabled")
    check_document_types(info, label)

# ---------- minimal structured YAML (mapping scalars + sources list) ---
def yaml_scalars(text, label, skip_prefixes=()):
    scalars, stack = {}, []
    for raw in text.splitlines():
        # strip comment outside quotes
        line, quote, cut = raw, None, len(raw)
        for i, c in enumerate(raw):
            if quote:
                if c == quote:
                    quote = None
            elif c in "\"'":
                quote = c
            elif c == "#" and (i == 0 or raw[i - 1] in " \t"):
                cut = i
                break
        line = raw[:cut].rstrip()
        if not line.strip():
            continue
        indent = len(line) - len(line.lstrip(" "))
        content = line.strip()
        is_list_item = content.startswith("- ")
        if is_list_item:
            content = content[2:].strip()
            indent += 2
            if ":" not in content:
                continue
        m = re.match(r'^"?([A-Za-z0-9_.\-/]+)"?\s*:\s*(.*)$', content)
        if not m:
            continue
        key, value = m.group(1), m.group(2).strip()
        while stack and stack[-1][0] >= indent:
            stack.pop()
        path = tuple(k for _, k in stack) + (key,)
        if value == "":
            stack.append((indent, key))
        else:
            quoted = len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'"
            scalar = value[1:-1] if quoted else value
            # List-item mappings (e.g. project.yml sources: - path: ...)
            # legitimately repeat keys; they are checked separately.
            if not is_list_item and not any(
                    path[:len(pre)] == pre for pre in skip_prefixes):
                if path in scalars and scalars[path][0] != scalar:
                    fail(f"{label}: duplicate/conflicting key {'.'.join(path)}")
                scalars.setdefault(path, (scalar, quoted))
            stack.append((indent, key))
    return scalars

def expect_scalar(scalars, path, want, label, quoted=None):
    got = scalars.get(path)
    check(got is not None, f"{label}: missing {'.'.join(path)}")
    check(got[0] == want, f"{label}: {'.'.join(path)} = {got[0]!r}, expected {want!r}")
    if quoted is not None:
        check(got[1] is quoted,
              f"{label}: {'.'.join(path)} must be {'quoted' if quoted else 'unquoted'}")

def check_project_yml(root):
    text = (root / "project.yml").read_text(encoding="utf-8")
    s = yaml_scalars(text, "project.yml",
                     skip_prefixes=[("targets", "MuseLauncher", "sources"),
                                    ("targets", "MuseLauncherTests", "sources")])
    expect_scalar(s, ("name",), "MuseLauncher", "project.yml")
    expect_scalar(s, ("options", "bundleIdPrefix"), "com.misskey24", "project.yml")
    expect_scalar(s, ("options", "deploymentTarget", "iOS"), "17.0", "project.yml", quoted=True)
    expect_scalar(s, ("options", "developmentLanguage"), "en", "project.yml")
    expect_scalar(s, ("options", "minimumXcodeGenVersion"), "2.49.1", "project.yml", quoted=True)
    expect_scalar(s, ("options", "xcodeVersion"), "26.4", "project.yml", quoted=True)
    expect_scalar(s, ("options", "useBaseInternationalization"), "false", "project.yml")
    post_gen = s.get(("options", "postGenCommand"), ("", False))[0]
    for needle in ("knownRegions", "zh-Hans",
                   "MuseLauncher.xcodeproj/project.pbxproj"):
        check(needle in post_gen,
              f"project.yml postGenCommand lacks {needle}: {post_gen!r}")
    base = ("targets", "MuseLauncher", "settings", "base")
    for key, want in [
        ("PRODUCT_BUNDLE_IDENTIFIER", BUNDLE), ("PRODUCT_NAME", "MuseLauncher"),
        ("MARKETING_VERSION", VERSION), ("CURRENT_PROJECT_VERSION", BUILD),
        ("IPHONEOS_DEPLOYMENT_TARGET", "17.0"), ("TARGETED_DEVICE_FAMILY", "1"),
        ("SWIFT_VERSION", "5.0"), ("INFOPLIST_FILE", "Info.plist"),
        ("GENERATE_INFOPLIST_FILE", "NO"), ("ASSETCATALOG_COMPILER_APPICON_NAME", "AppIcon"),
        ("ENABLE_PREVIEWS", "NO"), ("ENABLE_USER_SCRIPT_SANDBOXING", "YES"),
        ("SUPPORTS_MACCATALYST", "NO"), ("SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD", "NO"),
        # targeted (not minimal, not complete): Swift 5 language mode, so
        # strict-concurrency findings are warnings, never build errors.
        # Raising to complete needs a warning-free CI run first.
        ("SWIFT_STRICT_CONCURRENCY", "targeted"),
        ("SOURCE_COMMIT", ""),
    ]:
        expect_scalar(s, base + (key,), want, "project.yml")
    expect_scalar(s, ("targets", "MuseLauncher", "type"), "application", "project.yml")
    expect_scalar(s, ("targets", "MuseLauncher", "platform"), "iOS", "project.yml")
    # Explicit source/resource classification, in order. Only the
    # app target's sources: block is classified here; the
    # MuseLauncherTests target has its own sources: block (Tests)
    # which must not append to the app entries. Track the current
    # target block (two-space indent under targets:) explicitly.
    entries, current = [], None
    in_sources = False
    in_app_target = False
    for raw in text.splitlines():
        if re.match(r"^  MuseLauncher:\s*(#.*)?$", raw):
            in_app_target = True
            continue
        if in_app_target and re.match(r"^  \S", raw):
            in_app_target = False
            in_sources = False
            continue
        if not in_app_target:
            continue
        stripped = raw.strip()
        if re.match(r"^sources:\s*(#.*)?$", stripped) and raw.startswith("    "):
            in_sources = True
            continue
        if in_sources:
            m = re.match(r"^- path:\s*(\S+)\s*$", stripped)
            if m:
                current = {"path": m.group(1)}
                entries.append(current)
                continue
            m = re.match(r"^buildPhase:\s*(\S+)\s*$", stripped)
            if m and current is not None:
                current["buildPhase"] = m.group(1)
                continue
            if stripped and not raw.startswith("      "):
                in_sources = False
    got = [(e.get("path"), e.get("buildPhase")) for e in entries]
    want = [("Sources", "sources"), ("Assets.xcassets", "resources"),
            ("PrivacyInfo.xcprivacy", "resources"),
            ("en.lproj", "resources"),
            ("zh-Hans.lproj", "resources")]
    check(got == want, f"project.yml sources/resources {got} != {want} "
                       "(.lproj directories must stay whole-directory resources, "
                       "never per-file InfoPlist.strings entries that can flatten)")
    # Unit-test target: exact type/platform/settings, Tests sources,
    # app dependency, Debug-only testability, scheme test action.
    expect_scalar(s, ("targets", "MuseLauncherTests", "type"),
                  "bundle.unit-test", "project.yml")
    expect_scalar(s, ("targets", "MuseLauncherTests", "platform"),
                  "iOS", "project.yml")
    tbase = ("targets", "MuseLauncherTests", "settings", "base")
    for key, want in [
        ("PRODUCT_BUNDLE_IDENTIFIER", BUNDLE + ".tests"),
        ("PRODUCT_NAME", "MuseLauncherTests"),
        ("MARKETING_VERSION", VERSION), ("CURRENT_PROJECT_VERSION", BUILD),
        ("IPHONEOS_DEPLOYMENT_TARGET", "17.0"),
        ("TARGETED_DEVICE_FAMILY", "1"), ("SWIFT_VERSION", "5.0"),
        ("GENERATE_INFOPLIST_FILE", "YES"),
        ("SWIFT_STRICT_CONCURRENCY", "targeted"),
        ("CODE_SIGNING_ALLOWED", "NO"),
        ("BUNDLE_LOADER", "$(TEST_HOST)"),
    ]:
        expect_scalar(s, tbase + (key,), want, "project.yml")
    test_host = s.get(tbase + ("TEST_HOST",), ("", False))[0]
    check("MuseLauncher.app" in test_host
          and "BUNDLE_EXECUTABLE_FOLDER_PATH" in test_host,
          f"project.yml TEST_HOST unexpected: {test_host!r}")
    expect_scalar(s, ("targets", "MuseLauncher", "settings",
                      "configs", "Debug", "ENABLE_TESTABILITY"),
                  "YES", "project.yml")
    for needle in ("- path: Tests", "- target: MuseLauncher",
                   "MuseLauncherTests: [test]"):
        check(needle in text, f"project.yml lacks {needle!r}")

def check_icon(root):
    appicon = root / "Assets.xcassets/AppIcon.appiconset"
    contents = json.loads((appicon / "Contents.json").read_text(encoding="utf-8"))
    images = contents.get("images", [])
    check(len(images) == 1 and images[0].get("filename") == "icon-1024.png"
          and images[0].get("idiom") == "universal"
          and images[0].get("platform") == "ios"
          and images[0].get("size") == "1024x1024",
          f"AppIcon Contents.json unexpected: {images}")
    root_contents = json.loads((root / "Assets.xcassets/Contents.json").read_text(encoding="utf-8"))
    check(root_contents.get("info", {}).get("version") == 1, "Assets.xcassets Contents.json version != 1")
    data = (appicon / "icon-1024.png").read_bytes()
    check(data[:8] == b"\x89PNG\r\n\x1a\n", "icon-1024.png is not a PNG")
    pos, width, height, color_type, chunks = 8, None, None, None, []
    while pos + 8 <= len(data):
        length = struct.unpack(">I", data[pos:pos + 4])[0]
        kind = data[pos + 4:pos + 8].decode("ascii", "replace")
        chunks.append(kind)
        if kind == "IHDR":
            width, height = struct.unpack(">II", data[pos + 8:pos + 16])
            color_type = data[pos + 17]
        pos += 12 + length
        if kind == "IEND":
            break
    check((width, height) == (1024, 1024), f"icon is {width}x{height}, expected 1024x1024")
    check(color_type not in (4, 6) and "tRNS" not in chunks,
          "app icon must not have an alpha channel")

def check_localization(root):
    text = (root / "Sources/Localization.swift").read_text(encoding="utf-8")
    pat = re.compile(r'"([A-Za-z0-9_]+)":\s*Entry\(\s*zh:\s*"((?:\\.|[^"\\])*)"'
                     r'\s*,\s*en:\s*"((?:\\.|[^"\\])*)"', re.S)
    rows = pat.findall(text)
    declared = re.findall(r'^\s*"([A-Za-z0-9_]+)":\s*Entry\(', text, re.M)
    check(len(rows) == len(declared),
          f"Localization.swift: {len(declared)} entries but only {len(rows)} parse as "
          "Entry(zh:en:) string literals (interpolation/multiline literal?)")
    keys = [k for k, _, _ in rows]
    dupes = [k for k, n in collections.Counter(keys).items() if n > 1]
    check(not dupes, f"Localization.swift duplicate keys {dupes}")
    spec = lambda s: collections.Counter(
        re.findall(r"%(?:\d+\$)?[@dfisluUxXoOeEgG%]", s))
    for key, zh, en in rows:
        check(zh.strip() and en.strip(), f"L10n {key} has an empty zh/en string")
        check(spec(zh) == spec(en),
              f"L10n {key} format specifiers differ zh {dict(spec(zh))} vs en {dict(spec(en))}")
        if key != "language_en":
            check(zh != en, f"L10n {key} identical in zh and en")
    used = {}
    for f in sorted((root / "Sources").glob("*.swift")):
        if f.name == "Localization.swift":
            continue
        body = f.read_text(encoding="utf-8")
        for m in re.finditer(r'(?:\bt|\.t|L10n\.text|fdText|Feature\w*L10n\.text)\(\s*"([A-Za-z0-9_]+)"', body):
            used.setdefault(m.group(1), []).append(f.name)
    missing = sorted(set(used) - set(keys))
    # No duplicate in-file L10n tables: every wrapper (fdText,
    # Feature*L10n) resolves against the central table
    # above, so an Entry(zh:en:) table anywhere else can only
    # drift from it (four such tables were removed in (50)).
    for f in sorted((root / "Sources").glob("*.swift")):
        if f.name == "Localization.swift":
            continue
        body = f.read_text(encoding="utf-8")
        check(not re.search(r'\b(?:FDEntry|Entry)\(\s*zh:', body),
              f"{f.name}: duplicate in-file L10n table entry; "
              "put the key in Localization.swift instead")
    check(not missing, f"L10n keys used but not defined: {missing}")
    unused = sorted(set(keys) - set(used))
    print(f"L10n: {len(keys)} keys, {len(used)} literal uses, "
          f"{len(unused)} not literal-referenced (dynamic use or dead; not a failure)")

def check_privacy_api_symbols(root):
    # Static tripwire only: it cannot prove an API is (not) used, but a
    # new required-reason symbol must fail CI until a human updates
    # PrivacyInfo.xcprivacy + PRIVACY above + README together.
    patterns = {
        "NSPrivacyAccessedAPICategoryUserDefaults": r"\bUserDefaults\b",
        "NSPrivacyAccessedAPICategoryDiskSpace":
            r"volumeAvailableCapacity|volumeTotalCapacity|statvfs|NSFileSystemFreeSize",
        "NSPrivacyAccessedAPICategoryFileTimestamp":
            r"creationDate|contentModificationDate|fileModificationDate|"
            r"NSFileCreationDate|NSFileModificationDate|getattrlist|\bstat\(|\bfstat\(|\blstat\(",
        "NSPrivacyAccessedAPICategorySystemBootTime": r"systemUptime|mach_absolute_time",
        "NSPrivacyAccessedAPICategoryActiveKeyboards": r"activeInputModes|UITextInputMode",
    }
    detected = set()
    for f in sorted((root / "Sources").glob("*.swift")):
        body = f.read_text(encoding="utf-8")
        for cat, pat in patterns.items():
            if re.search(pat, body):
                detected.add(cat)
    undeclared = sorted(detected - set(PRIVACY))
    check(not undeclared,
          f"required-reason API symbols for undeclared categories {undeclared}; "
          "manual privacy review required before shipping")

def check_share_overlay(root):
    # B6: the share extension is an OPTIONAL overlay. The
    # default project.yml must stay extension-free (zero
    # compile/signing risk for the unsigned build), while
    # project-share.yml carries the extension target with
    # versions/bundle ids in sync and matching app-group
    # entitlements on both targets.
    project = (root / "project.yml").read_text(encoding="utf-8")
    for forbidden in ("ShareExtension", "app-extension",
                      "CODE_SIGN_ENTITLEMENTS",
                      "MuseShareExtension"):
        check(forbidden not in project,
              f"project.yml must not reference the optional "
              f"share extension: found {forbidden}")
    share = (root / "project-share.yml").read_text(encoding="utf-8")
    for needle in ("MuseShareExtension", "type: app-extension",
                   "com.misskey24.muselauncher.share",
                   f'MARKETING_VERSION: "{VERSION}"',
                   f'CURRENT_PROJECT_VERSION: "{BUILD}"',
                   "CODE_SIGN_ENTITLEMENTS: MuseLauncher.entitlements",
                   "CODE_SIGN_ENTITLEMENTS: "
                   "ShareExtension/ShareExtension.entitlements",
                   "INFOPLIST_FILE: ShareExtension/Info.plist",
                   "embed: true"):
        check(needle in share,
              f"project-share.yml lacks {needle!r}")
    check(share.count(f'CURRENT_PROJECT_VERSION: "{BUILD}"') == 2,
          "project-share.yml app+extension build must both be "
          f"{BUILD}")
    info = plistlib.loads(
        (root / "ShareExtension/Info.plist").read_bytes())
    ext = info.get("NSExtension", {})
    check(ext.get("NSExtensionPointIdentifier")
          == "com.apple.share-services",
          "ShareExtension NSExtensionPointIdentifier wrong")
    check(str(ext.get("NSExtensionPrincipalClass", ""))
          .endswith(".ShareViewController"),
          "ShareExtension principal class wrong")
    group = "group.com.misskey24.muselauncher"
    for rel in ("MuseLauncher.entitlements",
                "ShareExtension/ShareExtension.entitlements"):
        ent = plistlib.loads((root / rel).read_bytes())
        check(ent.get("com.apple.security.application-groups")
              == [group], f"{rel} app group != [{group}]")
    privacy = plistlib.loads(
        (root / "ShareExtension/PrivacyInfo.xcprivacy")
        .read_bytes())
    got = {e["NSPrivacyAccessedAPIType"]:
           e["NSPrivacyAccessedAPITypeReasons"]
           for e in privacy.get("NSPrivacyAccessedAPITypes", [])}
    check(got == {"NSPrivacyAccessedAPICategoryUserDefaults":
                  ["CA92.1"]},
          f"ShareExtension privacy pairing wrong: {got}")
    for rel in ("Sources/FeatureSystem.swift",
                "ShareExtension/ShareViewController.swift"):
        body = (root / rel).read_text(encoding="utf-8")
        check(group in body and "ml.pendingShareQueue.v1" in body,
              f"{rel} pending-share group/key out of sync")

def check_manifest_copies(root, manifest):
    # The three hard-coded CI copies of the 59-file list
    # (build.yml guard, unpack-source.yml REQUIRED,
    # codemagic.yaml) must match Scripts/source-manifest.txt
    # verbatim, entry for entry, in order -- including exact
    # indentation. These lists live inside YAML block scalars
    # indented 10 spaces; one entry indented further (the
    # 1.5.7 (49) Sources/Scripts.swift line carried 10 extra
    # spaces in build.yml and codemagic.yaml) survives the
    # YAML dedent as a leading-space path that matches no
    # tracked file, failing the guard on a clean tree. A
    # sorted-set comparison in CI could not see that locally;
    # this check can.
    for rel, var in ((".github/workflows/build.yml", "EXPECTED_FILES"),
                     (".github/workflows/unpack-source.yml", "REQUIRED"),
                     ("codemagic.yaml", "EXPECTED_FILES")):
        lines = (root / rel).read_text(encoding="utf-8").splitlines()
        starts = [i for i, ln in enumerate(lines)
                  if f'{var}="' in ln]
        check(len(starts) == 1,
              f"{rel}: expected exactly one {var}= list, found {len(starts)}")
        i = starts[0]
        first = lines[i].split(f'{var}="', 1)[1]
        entries = [first]
        indent = len(lines[i]) - len(lines[i].lstrip(" "))
        for ln in lines[i + 1:]:
            check(ln.startswith(" " * indent)
                  and not ln[indent:].startswith(" "),
                  f"{rel}: manifest entry line has wrong indentation "
                  f"(expected exactly {indent} spaces): {ln!r}")
            entry = ln[indent:]
            if entry.endswith('"'):
                entries.append(entry[:-1])
                break
            entries.append(entry)
        else:
            fail(f"{rel}: {var} list is not terminated")
        check(entries == manifest,
              f"{rel}: {var} list != Scripts/source-manifest.txt verbatim; "
              f"first diff: "
              f"{next((f'{a!r} != {b!r}' for a, b in zip(entries, manifest) if a != b), f'length {len(entries)} != {len(manifest)}')}")

def check_swift_escapes(root, manifest):
    # Non-raw Swift strings: only \\ \" \' \n \r \t \0 \( and
    # \u{...} are legal escapes. JS regex escapes (\s, \u00a0)
    # must be doubled (\\s, \\u00a0) or use a #""" raw literal;
    # \u00a0 alone is a compile error swiftc parse catches but
    # the structured/selftest modes (no swiftc) used to miss.
    valid = set('\\"\'' + "nrt0(")
    for rel in manifest:
        if not rel.endswith(".swift"):
            continue
        lines = (root / rel).read_text(encoding="utf-8").splitlines()
        multiline_lines = set()
        i = 0
        while i < len(lines):
            m = re.search(r'(#+)"""|"""', lines[i])
            if not m:
                i += 1
                continue
            hashes = m.group(1) or ""
            if '"""' + hashes in lines[i][m.end():]:
                i += 1
                continue
            i += 1
            while i < len(lines) and not re.match(
                    r'\s*"""' + re.escape(hashes), lines[i]):
                multiline_lines.add(i + 1)
                if not hashes:
                    for em in re.finditer(r"\\(.)", lines[i]):
                        c = em.group(1)
                        if c == "u" and lines[i][em.end():em.end()+1] == "{":
                            continue
                        check(c in valid,
                              f"{rel}:{i+1} illegal Swift string escape "
                              f"\\{c} (JS regex must double it: \\\\{c})")
                i += 1
            i += 1
        for lineno, line in enumerate(lines, 1):
            if lineno in multiline_lines:
                continue  # already checked above (raw bodies exempt)
            if line.lstrip().startswith("//") or '"""' in line:
                continue
            # await cannot suspend inside the autoclosure RHS of
            # && / || / ?? (compile error); branch instead.
            # Strip string literals and trailing comments first so
            # JS-in-Swift text cannot false-positive; also catch
            # the operator-at-EOL / await-on-next-line shape.
            code = re.sub(r'"(?:\\.|[^"\\])*"', '""', line)
            code = code.split("//", 1)[0]
            await_rhs = r"[(!\s]*(try[?!]?\s+)?await\b"
            bad = re.search(r"(&&|\|\||\?\?)" + await_rhs, code)
            if not bad and lineno >= 2:
                prev = re.sub(r'"(?:\\.|[^"\\])*"', '""',
                              lines[lineno - 2]).split("//", 1)[0]
                if re.search(r"(&&|\|\||\?\?)\s*$", prev):
                    bad = re.match(r"\s*" + await_rhs, code)
            check(not bad, f"{rel}:{lineno} await on autoclosure RHS")
            for sm in re.finditer(r'(?<!#)"((?:\\.|[^"\\])*)"', line):
                s = sm.group(1)
                for em in re.finditer(r"\\(.)", s):
                    c = em.group(1)
                    if c == "u" and s[em.end():em.end()+1] == "{":
                        continue
                    check(c in valid,
                          f"{rel}:{lineno} illegal Swift string escape \\{c}")

def structured(root):
    check((root / "project.yml").is_file(), f"{root} is not the repo root")
    check(not (root / "hidden").exists() and not (root / "hidden").is_symlink(),
          "hidden/ must not be in the repository")
    manifest_text = (root / "Scripts/source-manifest.txt").read_text(encoding="utf-8")
    manifest = [ln.strip() for ln in manifest_text.splitlines()
                if ln.strip() and not ln.startswith("#")]
    check(len(manifest) == 59, f"manifest has {len(manifest)} entries, expected 59")
    check(manifest == sorted(manifest), "manifest is not sorted")
    check(len(set(manifest)) == 59, "manifest has duplicates")
    for rel in manifest:
        p = root / rel
        check(not p.is_symlink() and p.is_file() and p.stat().st_size > 0,
              f"manifest file missing/empty/symlink: {rel}")
        if rel.endswith(".sh"):
            check(os.access(p, os.X_OK), f"script is not executable: {rel}")
    # Actual tree vs manifest (build junk excluded; anything else extra
    # would be silently omitted from the source package).
    junk_dirs = {".git", "build", "Payload", "DerivedData", ".build", "xcuserdata"}
    junk_files = {".DS_Store", "MuseLauncher-1.5.8-source.zip"}
    actual = []
    for dirpath, dirnames, filenames in os.walk(root):
        rel_dir = Path(dirpath).relative_to(root)
        dirnames[:] = [d for d in dirnames
                       if d not in junk_dirs and not d.endswith((".xcodeproj", ".xcarchive"))]
        for name in filenames:
            rel = str(rel_dir / name) if str(rel_dir) != "." else name
            if name in junk_files or name.endswith((".ipa", ".ipa.sha256")):
                continue
            actual.append(rel)
    check(sorted(actual) == manifest,
          f"tree file set != 59-file manifest; extra={sorted(set(actual)-set(manifest))} "
          f"missing={sorted(set(manifest)-set(actual))}")
    check_manifest_copies(root, manifest)
    check_swift_escapes(root, manifest)
    swift = sorted(p.name for p in (root / "Sources").glob("*.swift"))
    manifest_swift = sorted(Path(m).name for m in manifest if m.startswith("Sources/"))
    check(swift == manifest_swift, f"Sources/*.swift {swift} != manifest {manifest_swift}")
    test_swift = sorted(p.name for p in (root / "Tests" / "MuseLauncherTests").glob("*.swift"))
    manifest_tests = sorted(Path(m).name for m in manifest
                            if m.startswith("Tests/"))
    check(test_swift == manifest_tests and len(test_swift) == 3,
          f"Tests/*.swift {test_swift} != manifest {manifest_tests}")
    for name in test_swift:
        body = (root / "Tests" / "MuseLauncherTests" / name).read_text(encoding="utf-8")
        check("@testable import MuseLauncher" in body
              and "XCTestCase" in body,
              f"Tests/{name} must @testable-import MuseLauncher "
              "and define an XCTestCase")
    info = plistlib.loads((root / "Info.plist").read_bytes())
    check_info_common(info, "source")
    check(info.get("CFBundleShortVersionString") == "$(MARKETING_VERSION)",
          "source Info.plist version must be $(MARKETING_VERSION)")
    check(info.get("CFBundleVersion") == "$(CURRENT_PROJECT_VERSION)",
          "source Info.plist build must be $(CURRENT_PROJECT_VERSION)")
    check(info.get("CFBundleIdentifier") == "$(PRODUCT_BUNDLE_IDENTIFIER)",
          "source Info.plist bundle id must be $(PRODUCT_BUNDLE_IDENTIFIER)")
    check(info.get("MuseLauncherSourceCommit") == "$(SOURCE_COMMIT)",
          "source Info.plist must stamp $(SOURCE_COMMIT) (CI overrides it; "
          "manual builds leave it empty and are distinguishable by that)")
    check_privacy((root / "PrivacyInfo.xcprivacy").read_bytes(), "source")
    en = parse_strings((root / "en.lproj/InfoPlist.strings").read_bytes(), "source en")
    zh = parse_strings((root / "zh-Hans.lproj/InfoPlist.strings").read_bytes(), "source zh-Hans")
    check_strings_pair(en, zh, "source")
    check_project_yml(root)
    check_share_overlay(root)
    check_icon(root)
    check_localization(root)
    check_privacy_api_symbols(root)
    cm = yaml_scalars((root / "codemagic.yaml").read_text(encoding="utf-8"), "codemagic.yaml",
                      skip_prefixes=[("workflows", "ios-unsigned", "scripts"),
                                     ("workflows", "ios-unsigned", "artifacts")])
    expect_scalar(cm, ("workflows", "ios-unsigned", "environment", "xcode"),
                  "26.4", "codemagic.yaml", quoted=True)
    for wf in ("build.yml", "unpack-source.yml"):
        body = (root / ".github/workflows" / wf).read_text(encoding="utf-8")
        for m in re.finditer(r"^\s*-?\s*uses:\s*(\S+)", body, re.M):
            check(re.fullmatch(r"[\w.-]+/[\w.-]+@[0-9a-f]{40}", m.group(1)),
                  f"{wf}: action not pinned to a full commit SHA: {m.group(1)}")
    unpack_yml = (root / ".github/workflows/unpack-source.yml").read_text(encoding="utf-8")
    check(f'CURRENT_PROJECT_VERSION: "{BUILD}"' in unpack_yml,
          f"unpack-source.yml must pin CURRENT_PROJECT_VERSION to current BUILD {BUILD}")
    build_yml = (root / ".github/workflows/build.yml").read_text(encoding="utf-8")
    check("paths-ignore: [MuseLauncher-1.5.8-source.zip]" in build_yml,
          "build.yml must paths-ignore the source zip")
    check("if: github.ref == 'refs/heads/main'" in build_yml,
          "build.yml publish must stay main-only")
    check("xcodebuild test" in build_yml
          and "-only-testing:MuseLauncherTests" in build_yml,
          "build.yml must run the MuseLauncherTests unit tests")
    gitignore = [ln.strip() for ln in (root / ".gitignore").read_text(encoding="utf-8").splitlines()]
    for needed in ("hidden/", "build/", "Payload/", "*.ipa", "*.xcodeproj/"):
        check(needed in gitignore, f".gitignore lacks {needed}")
    check("MuseLauncher-1.5.8-source.zip" not in gitignore and "*.zip" not in gitignore,
          ".gitignore must not ignore the source zip (unpack trigger)")
    readme = (root / "README.md").read_text(encoding="utf-8")
    for needle in (f"{VERSION} ({BUILD})", BUNDLE, "Xcode 26.4", "2.49.1"):
        check(needle in readme, f"README.md lacks {needle}")
    # Version needles in every build surface (68 audit P3):
    # a build-number bump that misses one file must fail
    # here, not ship a mismatched workflow/codemagic tree.
    for rel in (".github/workflows/build.yml",
                ".github/workflows/unpack-source.yml",
                "codemagic.yaml"):
        body = (root / rel).read_text(encoding="utf-8")
        check(f"{VERSION} ({BUILD})" in body,
              f"{rel} lacks version needle {VERSION} ({BUILD})")
    check(f'[ "$BUILD" != "{BUILD}" ]' in unpack_yml,
          "unpack-source.yml build pin out of sync")
    check(f'--title "MuseLauncher {VERSION} ({BUILD})"'
          in build_yml,
          "build.yml release title version out of sync")
    print(f"Structured checks passed: {VERSION} ({BUILD}), {BUNDLE}, "
          f"59-file manifest, privacy pairing, bilingual strings, L10n, icon.")

def check_macho(data, label):
    check(len(data) > 64, f"{label}: executable too small")
    magic = data[:4]
    check(magic not in (b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca",
                        b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca"),
          f"{label}: fat binary; expected a thin arm64 executable only")
    check(magic == b"\xcf\xfa\xed\xfe", f"{label}: not a 64-bit Mach-O (magic {magic.hex()})")
    cputype, _sub, filetype, ncmds, sizeofcmds = struct.unpack("<IIIII", data[4:24])
    check(cputype == 0x0100000C, f"{label}: CPU type {cputype:#x} is not arm64")
    check(filetype == 2, f"{label}: Mach-O filetype {filetype} is not MH_EXECUTE")
    pos, minos, platform = 32, None, None
    for _ in range(ncmds):
        check(pos + 8 <= 32 + sizeofcmds and pos + 8 <= len(data),
              f"{label}: truncated Mach-O load commands")
        cmd, cmdsize = struct.unpack("<II", data[pos:pos + 8])
        check(cmdsize >= 8 and pos + cmdsize <= len(data),
              f"{label}: bad Mach-O load command size")
        if cmd == 0x32 and cmdsize >= 24:  # LC_BUILD_VERSION
            platform, minos = struct.unpack("<II", data[pos + 8:pos + 16])
        elif cmd == 0x25 and cmdsize >= 16:  # LC_VERSION_MIN_IPHONEOS
            platform, minos = 2, struct.unpack("<I", data[pos + 8:pos + 12])[0]
        pos += cmdsize
    check(minos is not None, f"{label}: no LC_BUILD_VERSION/LC_VERSION_MIN_IPHONEOS")
    decoded = f"{minos >> 16}.{(minos >> 8) & 0xFF}"
    check(decoded == "17.0", f"{label}: Mach-O minimum OS {decoded} != 17.0")
    check(platform == 2, f"{label}: Mach-O platform {platform} is not iOS (2)")

def check_ipa(path, expect_commit):
    check(Path(path).is_file(), f"IPA not found: {path}")
    with zipfile.ZipFile(path) as z:
        infos = z.infolist()
        names = [i.filename for i in infos]
        check(len(names) == len(set(names)), "IPA has duplicate entries")
        for i in infos:
            parts = i.filename.split("/")
            check(not i.filename.startswith("/") and ".." not in parts and "\\" not in i.filename,
                  f"IPA entry escapes Payload: {i.filename}")
            mode = (i.external_attr >> 16) & 0xFFFF
            check((mode & 0o170000) != 0o120000, f"IPA symlink entry: {i.filename}")
            check(not i.filename.startswith("__MACOSX/") and ".DS_Store" not in parts,
                  f"IPA contains junk entry: {i.filename}")
        apps = sorted({n.split("/")[1] for n in names
                       if n.startswith("Payload/") and len(n.split("/")) > 2
                       and n.split("/")[1].endswith(".app")})
        check(apps == ["MuseLauncher.app"], f"expected one MuseLauncher.app, got {apps}")
        top = {n.split("/")[0] for n in names if n.strip("/")}
        check(top == {"Payload"}, f"IPA top level {sorted(top)} != [Payload]")
        base = "Payload/MuseLauncher.app/"
        for required in ("Info.plist", "PrivacyInfo.xcprivacy", "Assets.car",
                         "en.lproj/InfoPlist.strings", "zh-Hans.lproj/InfoPlist.strings"):
            check(base + required in names, f"IPA lacks {required}")
            check(z.getinfo(base + required).file_size > 0, f"IPA {required} is empty")
        check(base + "embedded.mobileprovision" not in names,
              "unsigned IPA must not contain a provisioning profile")
        check(z.getinfo(base + "Assets.car").file_size > 1024,
              "Assets.car suspiciously small (icon/catalog not compiled?)")
        info = plistlib.loads(z.read(base + "Info.plist"))
        check_info_common(info, "IPA")
        check(info.get("CFBundleShortVersionString") == VERSION, "IPA version != 1.5.8")
        check(info.get("CFBundleVersion") == BUILD, f"IPA build != {BUILD}")
        check(info.get("CFBundleIdentifier") == BUNDLE, "IPA Bundle ID changed")
        check(info.get("MinimumOSVersion") == "17.0", "IPA MinimumOSVersion != 17.0")
        check(info.get("UIDeviceFamily") == [1], "IPA UIDeviceFamily != [1] (iPhone only)")
        check(info.get("CFBundleSupportedPlatforms") == ["iPhoneOS"],
              "IPA CFBundleSupportedPlatforms != [iPhoneOS]")
        icon_name = (info.get("CFBundleIcons", {}).get("CFBundlePrimaryIcon", {})
                     .get("CFBundleIconName") or info.get("CFBundleIconName"))
        check(icon_name == "AppIcon", f"IPA icon name {icon_name!r} != AppIcon")
        stamp = info.get("MuseLauncherSourceCommit", "")
        if expect_commit:
            check(stamp == expect_commit,
                  f"IPA source-commit stamp {stamp!r} != expected {expect_commit} "
                  "(stale/other-commit IPA must not publish under this run)")
        elif stamp:
            check(re.fullmatch(r"[0-9a-f]{40}", stamp) is not None,
                  f"IPA source-commit stamp is not a commit SHA: {stamp!r}")
        exe = info.get("CFBundleExecutable")
        check(exe and base + exe in names, "IPA lacks its executable")
        exe_info = z.getinfo(base + exe)
        check(((exe_info.external_attr >> 16) & 0o111) != 0,
              "IPA executable lacks an execute permission bit")
        check_macho(z.read(base + exe), "IPA")
        check_privacy(z.read(base + "PrivacyInfo.xcprivacy"), "IPA")
        en = parse_strings(z.read(base + "en.lproj/InfoPlist.strings"), "IPA en")
        zh = parse_strings(z.read(base + "zh-Hans.lproj/InfoPlist.strings"), "IPA zh-Hans")
        check_strings_pair(en, zh, "IPA")
    print(f"IPA verified: MuseLauncher {VERSION} ({BUILD}), {BUNDLE}, min iOS 17.0, "
          f"thin arm64, icon/document types/strings/privacy OK"
          + (f", commit {expect_commit[:12]}" if expect_commit else ""))

def check_pbx(path, root):
    text = Path(path).read_text(encoding="utf-8")
    build_files = {}
    for m in re.finditer(r"([0-9A-F]{24}) /\* (.+?) \*/ = \{isa = PBXBuildFile; "
                         r"fileRef = ([0-9A-F]{24}) /\* (.+?) \*/;", text):
        build_files[m.group(1)] = m.group(4)
    file_refs = {}
    for m in re.finditer(r"([0-9A-F]{24}) /\* (.+?) \*/ = \{isa = PBXFileReference;([^}]*)\};", text):
        pm = re.search(r"path = (\"[^\"]+\"|[^;]+);", m.group(3))
        file_refs[m.group(1)] = (m.group(2), pm.group(1).strip('" ') if pm else "")
    variants = {}
    for m in re.finditer(r"([0-9A-F]{24}) /\* (.+?) \*/ = \{\s*isa = PBXVariantGroup;(.*?)\};",
                         text, re.S):
        children = re.findall(r"([0-9A-F]{24}) /\* (.+?) \*/", m.group(3).split("name =")[0])
        variants[m.group(1)] = (m.group(2), children)
    def phase_files(isa):
        # Union over every target's phase of this kind: with the
        # MuseLauncherTests target there are two Sources phases,
        # and taking only the first could check the test target's
        # files against the app expectations (or vice versa).
        blocks = re.findall(r"isa = " + isa + r";.*?files = \((.*?)\);",
                            text, re.S)
        check(blocks, f"generated project has no {isa}")
        files = []
        for block in blocks:
            files.extend(re.findall(
                r"([0-9A-F]{24}) /\* (.+?) \*/", block))
        return files
    resources = phase_files("PBXResourcesBuildPhase")
    resource_names = {name.split(" in ")[0] for _, name in resources}
    for needed in ("PrivacyInfo.xcprivacy", "Assets.xcassets"):
        check(needed in resource_names,
              f"generated project Copy Bundle Resources lacks {needed}: {sorted(resource_names)}")
    # project.yml lists the .lproj directories as whole-directory
    # resources. XcodeGen may keep them as en.lproj/zh-Hans.lproj folder
    # references in Copy Bundle Resources, or derive the classic
    # InfoPlist.strings variant group (en + zh-Hans children) from them;
    # either lands en.lproj/ and zh-Hans.lproj/ inside the .app. A bare
    # flattened InfoPlist.strings resource (no directories, no variant
    # group) is the failure this guards against.
    directory_resources = {"en.lproj", "zh-Hans.lproj"} <= resource_names
    strings_groups = [(gid, kids) for gid, (name, kids) in variants.items()
                      if name == "InfoPlist.strings"]
    variant_ok = False
    if len(strings_groups) == 1 and "InfoPlist.strings" in resource_names:
        kid_labels = []
        for kid_id, kid_name in strings_groups[0][1]:
            ref_name, ref_path = file_refs.get(kid_id, (kid_name, ""))
            kid_labels.append(f"{kid_name}|{ref_name}|{ref_path}")
        joined = " ".join(kid_labels)
        variant_ok = ("en" in joined and "zh-Hans" in joined
                      and joined.count("InfoPlist.strings") >= 2)
    check(directory_resources or variant_ok,
          "generated project Copy Bundle Resources lacks the bilingual "
          f".lproj resources (directory refs or variant group): {sorted(resource_names)}")
    sources = phase_files("PBXSourcesBuildPhase")
    source_names = {name.split(" in ")[0] for _, name in sources}
    expected_swift = {p.name for p in (root / "Sources").glob("*.swift")}
    check(expected_swift <= source_names,
          f"generated project Sources phase missing {sorted(expected_swift - source_names)}")
    expected_tests = {p.name for p in (root / "Tests" / "MuseLauncherTests").glob("*.swift")}
    check(expected_tests <= source_names,
          f"generated project test Sources phase missing "
          f"{sorted(expected_tests - source_names)}")
    regions = re.search(r"knownRegions = \((.*?)\);", text, re.S)
    region_tokens = []
    if regions:
        region_tokens = [a or b for a, b in re.findall(
            r'"([^"]+)"|([A-Za-z][A-Za-z0-9-]*)', regions.group(1))]
    check(sorted(region_tokens) == ["en", "zh-Hans"],
          f"generated project knownRegions {region_tokens} != [en, zh-Hans] "
          "(project.yml postGenCommand must pin exactly the shipped "
          "localizations; Base or a missing zh-Hans means it did not run)")
    for key, want in [("IPHONEOS_DEPLOYMENT_TARGET", {"17.0"}),
                      ("PRODUCT_BUNDLE_IDENTIFIER",
                       {BUNDLE, BUNDLE + ".tests"}),
                      ("MARKETING_VERSION", {VERSION}),
                      ("CURRENT_PROJECT_VERSION", {BUILD})]:
        values = set(re.findall(rf"\b{key} = \"?([^\";]+)\"?;", text))
        check(values == want, f"generated project {key} values {values} != {want}")
    print("Generated project verified: resources phase, bilingual .lproj resources, "
          f"{len(expected_swift)} app + {len(expected_tests)} test Swift "
          "sources, knownRegions, pinned settings.")

def check_build_settings(path):
    # xcodebuild -showBuildSettings for a scheme may print one
    # section per target (app + MuseLauncherTests); only the app
    # section carries the pinned IPA settings. Select it when
    # section headers are present, else parse the whole file.
    raw_lines = Path(path).read_text(encoding="utf-8").splitlines()
    sections, current_name, current = [], None, []
    for line in raw_lines:
        m = re.match(r"^Build settings for action \w+ and target (.+):$",
                     line)
        if m:
            if current_name is not None:
                sections.append((current_name, current))
            current_name, current = m.group(1), []
        else:
            current.append(line)
    if current_name is not None:
        sections.append((current_name, current))
    app_lines = next((lines for name, lines in sections
                      if name == "MuseLauncher"), raw_lines)
    settings = {}
    for line in app_lines:
        m = re.match(r"^\s+([A-Z_][A-Z0-9_]*) = (.*)$", line)
        if m:
            settings[m.group(1)] = m.group(2).strip()
    for key, want in [("MARKETING_VERSION", VERSION), ("CURRENT_PROJECT_VERSION", BUILD),
                      ("PRODUCT_BUNDLE_IDENTIFIER", BUNDLE),
                      ("IPHONEOS_DEPLOYMENT_TARGET", "17.0"),
                      ("TARGETED_DEVICE_FAMILY", "1"), ("SWIFT_VERSION", "5.0"),
                      ("SWIFT_STRICT_CONCURRENCY", "targeted"),
                      ("INFOPLIST_FILE", "Info.plist"),
                      ("ASSETCATALOG_COMPILER_APPICON_NAME", "AppIcon"),
                      ("SUPPORTS_MACCATALYST", "NO")]:
        check(settings.get(key) == want,
              f"resolved build setting {key} = {settings.get(key)!r}, expected {want!r}")
    stamp = settings.get("SOURCE_COMMIT", "")
    check(stamp == "" or re.fullmatch(r"[0-9a-f]{40}", stamp),
          f"resolved SOURCE_COMMIT is not empty/a commit SHA: {stamp!r}")
    print("Resolved build settings verified (version/Bundle ID/iOS 17/concurrency).")

def selftest(root):
    # P0-1/P2-3 runnable pure-logic suite (no iOS SDK; the
    # XCTest suite in Tests/ needs the macOS CI job). Mirrors the
    # #if DEBUG PureLogicSelfTests cases in WorkflowEngine.swift
    # and additionally extracts every multiline JS literal from
    # Scripts.swift/FeatureWeb.swift for `node --check`, plus a
    # functional run of the P2-1 bundle host dispatch. This is
    # a logic mirror, not a Swift compile: CI's swiftc parse +
    # Release build remain the Swift gate.
    import binascii, hashlib, io, subprocess, tempfile, time
    passed = []
    def ok(cond, name):
        check(cond, f"selftest {name} failed")
        passed.append(name)

    # URLPolicy mirror (exact/subdomain only).
    def host_matches(host, domains):
        h = host.lower()
        return any(h == d or h.endswith("." + d) for d in domains)
    ok(host_matches("muse.ai", ["muse.ai"]), "url.muse")
    ok(host_matches("www.muse.ai", ["muse.ai"]), "url.sub")
    ok(not host_matches("evilmuse.ai", ["muse.ai"]), "url.evil-prefix")
    ok(not host_matches("muse.ai.evil.example", ["muse.ai"]),
       "url.evil-suffix")
    url_policy = (root / "Sources/URLPolicy.swift").read_text(
        encoding="utf-8")
    ok('"https", "about", "blob", "data", "javascript"'
       in url_policy, "url.inapp-schemes-no-http")

    # WorkflowPlanParser mirror: deps, cycle, external ids.
    def has_cycle(nodes):
        deps = {n["id"]: n.get("dependencies", []) for n in nodes}
        state = {}
        def visit(node):
            if state.get(node) == 1:
                return True
            if state.get(node) == 2:
                return False
            state[node] = 1
            if any(visit(d) for d in deps.get(node, [])
                   if d in deps):
                return True
            state[node] = 2
            return False
        return any(visit(n) for n in deps)
    ok(not has_cycle([{"id": "a"},
                      {"id": "b", "dependencies": ["a"]}]),
       "plan.dag")
    ok(has_cycle([{"id": "a", "dependencies": ["b"]},
                  {"id": "b", "dependencies": ["a"]}]),
       "plan.cycle")

    # Send-state / retry-decision mirror (truth table).
    def is_sent(state, account, fp):
        return (state.get("baselineAccount") == account
                and state.get("baselineFp") == fp
                and state.get("sentAccount") == account
                and state.get("sentFp") == fp
                and state.get("sentAt") is not None)
    sent = {"baselineAccount": "A", "baselineFp": "fp",
            "sentAccount": "A", "sentFp": "fp", "sentAt": 1}
    ok(is_sent(sent, "A", "fp"), "send.isSent")
    ok(not is_sent(sent, "B", "fp"), "send.wrong-account")
    engine = (root / "Sources/WorkflowEngine.swift").read_text(
        encoding="utf-8")
    for needle in ("enum WorkflowRetryDecision",
                   "case waitForReply", "case normalizeNode",
                   "resetReplans", "static func mergedPlan",
                   "enum PureLogicSelfTests"):
        ok(needle in engine, f"engine.{needle}")

    # ZipArchive mirror: stored zip round-trip + CRC vector.
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_STORED) as z:
        z.writestr("a.txt", b"hello")
        z.writestr("dir/b.bin", bytes([0, 1, 2, 255]))
    with zipfile.ZipFile(io.BytesIO(buf.getvalue())) as z:
        ok(z.read("a.txt") == b"hello", "zip.roundtrip")
        ok(z.testzip() is None, "zip.crc-ok")
    ok(binascii.crc32(b"123456789") & 0xFFFFFFFF == 0xCBF43926,
       "zip.crc32-vector")
    zip_src = (root / "Sources/ZipArchive.swift").read_text(
        encoding="utf-8")
    ok("isValidEntryPath" in zip_src
       and '".."' in zip_src, "zip.traversal-guard")

    # CredentialArchive: envelope constants + PBKDF2 vector
    # (stdlib has no AES-GCM; the Swift DEBUG suite covers the
    # sealed round-trip, this pins format/KDF parameters).
    cred = (root / "Sources/CredentialArchive.swift").read_text(
        encoding="utf-8")
    for needle in ('magic = "MUSECRED"', "iterations: Int32 = 600_000",
                   "headerLength = 56", "tagLength = 16"):
        ok(needle in cred, f"cred.{needle}")
    derived = hashlib.pbkdf2_hmac(
        "sha256", b"password", b"salt", 1, 32)
    ok(derived.hex() == "120fb6cffcf8b32c43e7225256c4f837"
       "a86548c92ccc35480805987cb70be17b", "cred.pbkdf2-vector")

    # parseResetDate mirror: epoch s/ms window, stale refusal.
    def parse_reset(raw, now):
        horizon = now + 366 * 24 * 3600
        def valid(ts):
            return ts if now - 3600 < ts <= horizon else None
        if isinstance(raw, (int, float)):
            seconds = raw / 1000 if raw > 1e11 else raw
            return valid(seconds) if seconds > 0 else None
        return None
    now = time.time()
    ok(parse_reset(now + 3600, now) is not None, "quota.epoch-s")
    ok(parse_reset((now + 3600) * 1000, now) is not None,
       "quota.epoch-ms")
    ok(parse_reset(946684800, now) is None, "quota.stale")

    # Blob filename mirror: traversal + bidi strip.
    def sanitized(raw):
        name = raw.replace("\\", "/").rsplit("/", 1)[-1]
        name = "".join(c for c in name
                       if ord(c) not in (0x202E, 0x200E, 0xFEFF))
        return name.lstrip(". ") or "download"
    ok(sanitized("../../etc/passwd") == "passwd",
       "blob.traversal")
    ok("\u202e" not in sanitized("invoice\u202efdp.exe"),
       "blob.bidi")

    # Metrics / constraints tripwires.
    app_src = (root / "Sources/MuseLauncherApp.swift").read_text(
        encoding="utf-8")
    for needle in ("OSSignposter", "MXMetricManager",
                   "ColdStartToFirstFrame"):
        ok(needle in app_src, f"metrics.{needle}")
    store_src = (root / "Sources/WebViewStore.swift").read_text(
        encoding="utf-8")
    for needle in ("AccountSwitchToFirstScreen",
                   "MakeWebViewToDidFinish", "BackgroundRelease",
                   "beginBackgroundGraceIfNeeded",
                   "NavigationStateStore", "takeSnapshot",
                   "documentStartBundle", "documentEndDarkBundle"):
        ok(needle in store_src, f"store.{needle}")
    browser_src = (root / "Sources/BrowserWebView.swift").read_text(
        encoding="utf-8")
    for needle in ("DownloadConfirmWait", "BlobFinish",
                   "BlobFinalize"):
        ok(needle in browser_src, f"browser.{needle}")
    taskboard_src = (root / "Sources/TaskBoard.swift").read_text(
        encoding="utf-8")
    ok("TaskBoardRefresh" in taskboard_src, "taskboard.refresh-metric")
    bg = sum(
        (root / "Sources" / f).read_text(encoding="utf-8")
        .count("beginBackgroundTask")
        for f in os.listdir(root / "Sources")
        if f.endswith(".swift"))
    # Exactly two: delete-account data-store cleanup and the
    # 8s blob-write grace on backgrounding. No WebView keep-alive.
    ok(bg == 2, "constraints.background-task-count")

    # JS extraction + node --check (P2-3). Multiline Swift
    # literals only; interpolations become 0. Single-line
    # concatenated scripts are covered by the bundle run and
    # the Swift parse, noted in README.
    scripts = {}
    for rel in ("Sources/Scripts.swift", "Sources/FeatureWeb.swift"):
        text = (root / rel).read_text(encoding="utf-8")
        for m in re.finditer(
                r'(?:static let|static func|let) (\w+)[^\n=]*'
                r'(?:=[^\n]*)?"""(.*?)"""', text, re.S):
            name, body = m.group(1), m.group(2)
            lines = body.split("\n")
            # Swift strips the closing delimiter indentation;
            # approximate with the minimum non-empty indent.
            indents = [len(ln) - len(ln.lstrip(" "))
                       for ln in lines[1:] if ln.strip()]
            cut = min(indents) if indents else 0
            js = "\n".join(ln[cut:] if len(ln) >= cut else ln
                           for ln in lines)
            js = re.sub(r"\\\((?:[^()]|\([^()]*\))*\)", "0", js)
            # Swift literal decoding (P1-2): non-raw strings
            # decode escapes at compile time; simulate so a
            # source "\n" becomes a real newline for node.
            js = js.replace("\\\\", "\x00")
            js = (js.replace("\\n", "\n").replace("\\r", "\r")
                    .replace("\\t", "\t").replace('\\"', '"')
                    .replace("\\'", "'"))
            js = re.sub(r"\\u\{([0-9a-fA-F]+)\}",
                        lambda m: chr(int(m.group(1), 16)), js)
            js = js.replace("\x00", "\\")
            if "(" in js or "function" in js:
                scripts.setdefault(name, js)
    ok(len(scripts) >= 20, f"js.extracted-{len(scripts)}")
    node = None
    for cand in ("node", "nodejs"):
        try:
            subprocess.run([cand, "--version"],
                           capture_output=True, timeout=10)
            node = cand
            break
        except Exception:
            pass
    if node is None:
        print("selftest: node not found, JS syntax check "
              "skipped (CI macOS runners provide node)")
    else:
        with tempfile.TemporaryDirectory() as tmp:
            for name, js in sorted(scripts.items()):
                path = Path(tmp) / f"{name}.js"
                # Wrap: callAsyncJavaScript bodies use
                # top-level await/return, valid only in a
                # function; IIFE scripts nest harmlessly.
                path.write_text(
                    "(async function () {\n" + js + "\n});\n",
                    encoding="utf-8")
                proc = subprocess.run(
                    [node, "--check", str(path)],
                    capture_output=True, text=True, timeout=30)
                ok(proc.returncode == 0,
                   f"js.check.{name}: {proc.stderr[:200]}")
            # P2-1 bundle dispatch: muse-only module must not
            # run off muse.ai, and must run on it.
            bundle = (
                "(function () {\n"
                "  var isMuseHost = /(^|\\.)muse\\.ai$/i"
                ".test(location.hostname);\n"
                "  if (isMuseHost) { try {\n"
                + scripts.get("headerAvatarRepairScript", "")
                + "\n  } catch (e) {} }\n})();\n")
            for host, want in (("example.com", "undefined"),
                               ("muse.ai", "true")):
                harness = (
                    f"global.location = {{hostname: '{host}',"
                    " protocol: 'https:', pathname: '/',"
                    " href: 'https://x/' };\n"
                    "global.window = global;\n"
                    "global.document = {"
                    " addEventListener: function () {},"
                    " querySelectorAll: function () {"
                    " return []; },"
                    " documentElement: {} };\n"
                    + bundle
                    + "\nconsole.log(String("
                    "window.__mlHeaderAvatarRepair));\n")
                path = Path(tmp) / "bundle.js"
                path.write_text(harness, encoding="utf-8")
                proc = subprocess.run(
                    [node, str(path)], capture_output=True,
                    text=True, timeout=30)
                ok(proc.stdout.strip() == want,
                   f"js.bundle-dispatch.{host}="
                   f"{proc.stdout.strip()} err={proc.stderr[:200]}")
    print(f"Selftest passed: {len(passed)} checks "
          f"({len(scripts)} JS literals extracted).")

if MODE == "--selftest":
    selftest(Path(ARGS[0]).resolve() if ARGS else DEFAULT_ROOT)
elif MODE == "--structured":
    structured(Path(ARGS[0]).resolve() if ARGS else DEFAULT_ROOT)
elif MODE == "--ipa":
    check(len(ARGS) >= 1, "--ipa needs a path")
    expect = None
    rest = ARGS[1:]
    while rest:
        check(rest[0] == "--expect-commit" and len(rest) >= 2,
              f"unknown --ipa option {rest[0]}")
        expect = rest[1]
        check(re.fullmatch(r"[0-9a-f]{40}", expect) is not None,
              f"--expect-commit is not a full SHA: {expect}")
        rest = rest[2:]
    check_ipa(ARGS[0], expect)
elif MODE == "--pbx":
    check(len(ARGS) >= 1, "--pbx needs a project.pbxproj path")
    check_pbx(ARGS[0], Path(ARGS[1]).resolve() if len(ARGS) > 1 else DEFAULT_ROOT)
elif MODE == "--build-settings":
    check(len(ARGS) == 1, "--build-settings needs one file")
    check_build_settings(ARGS[0])
PY
fi
# Default mode: structured checks, then Swift syntax parse.
sh "$ROOT/Scripts/validate-swift-syntax.sh" --structured "$ROOT"
sh "$ROOT/Scripts/validate-swift-syntax.sh" --selftest "$ROOT"
if ! command -v swiftc >/dev/null 2>&1; then
  echo "error: swiftc not found; install Xcode Command Line Tools or Swift." >&2
  exit 2
fi
find "$ROOT/Sources" "$ROOT/ShareExtension" "$ROOT/Tests" -type f -name '*.swift' -print0 | xargs -0 swiftc -frontend -parse
printf '%s\n' "Swift syntax parse passed. (This is not an iOS/Xcode build or runtime test.)"
