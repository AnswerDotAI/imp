"Build and release helpers for Imp, run from a kernel session."

import re

from fastcore.utils import *
from fastcocoa.swifttool import build_app, mk_pkg, notarize

__all__ = ['imp_dir', 'imp_plist', 'imp_version', 'bump_imp', 'build_imp_ui', 'build_imp', 'build_imp_pkg', 'release_imp']

imp_dir = Path(__file__).parent  # the recipe lives in the repo it builds

# One entry per permission Imp can ask for, keyed by Info.plist name (NS{k}UsageDescription). macOS kills
# the process outright when a category is requested and its string is missing, and shows the string in the dialog.
_usage = dict(Microphone='record audio', Camera='use the camera', SpeechRecognition='transcribe speech',
    Contacts='read your contacts', CalendarsFullAccess='manage your calendars', AppleEvents='control other apps',
    RemindersFullAccess='manage your reminders', PhotoLibrary='access your photo library')
_doc_types = [dict(CFBundleTypeName='Imp Script', CFBundleTypeRole='Viewer', LSHandlerRank='Owner',
    LSItemContentTypes=['com.answerdotai.imp.script'])]
_uti_types = [dict(UTTypeIdentifier='com.answerdotai.imp.script', UTTypeDescription='Imp Script',
    UTTypeConformsTo=['public.plain-text'], UTTypeTagSpecification={'public.filename-extension': ['impsh']})]
imp_plist = ({f'NS{k}UsageDescription': f'so programs you run through Imp can {v}' for k,v in _usage.items()}
    | dict(CFBundleDocumentTypes=_doc_types, UTExportedTypeDeclarations=_uti_types))


def imp_version():
    "The version Imp reports, which is the one the bundle must claim"
    return re.search(r'impVersion = "([^"]+)"', (imp_dir/'Sources/Imp/main.swift').read_text())[1]


def bump_imp(
    part:int=2 # Version component to bump (`0`=major, `1`=minor, `2`=patch)
)->str: # New version string written to `Sources/Imp/main.swift`
    "Increment `impVersion` in `Sources/Imp/main.swift` and return the new version"
    from fastship.config import bump_version
    p = imp_dir/'Sources/Imp/main.swift'
    ver = bump_version(imp_version(), part=part)
    p.write_text(re.sub(r'(impVersion = ")[^"]+(")', rf'\g<1>{ver}\g<2>', p.read_text(), count=1))
    return ver


def build_imp_ui()->Path: # Built UI directory (`build/ui`)
    "Build the Svelte settings UI into `build/ui` via `vp build`"
    with working_directory(imp_dir): run('vp', 'build', '--logLevel', 'warn')
    return imp_dir/'build/ui'


def build_imp(
    hardened:bool=False # Hardened runtime blocks TCC prompts without a per-resource entitlement (see Imp's DEV.md)
):
    "Build, sign, and zip Imp, so its bundle id, version, usage strings, and signing flags live in one place"
    ver,icon = imp_version(),imp_dir/'art/icon/AppIcon.icon'
    ui = build_imp_ui() if (imp_dir/'node_modules').exists() else imp_dir/'build/ui'
    res = {'ui': ui} if (ui/'index.html').exists() else None
    return build_app(imp_dir, 'com.answerdotai.imp', hardened=hardened, app_icon=icon, deployment_target='14.0',
        resources=res, CFBundleShortVersionString=ver, CFBundleVersion=ver, **imp_plist)


def build_imp_pkg(
    profile:str=os.environ.get('NOTARY_PROFILE', 'notary-aai'), # Keychain profile for `xcrun notarytool` (None to skip notarization)
    identity:str=None # Developer ID Installer identity; auto-detected if None (False to skip signing)
)->Path: # Built `dist/Install-Imp.pkg` path
    "Build, sign, and optionally notarize the per-user `.pkg` installer for Imp"
    pkg = mk_pkg(imp_dir/'dist/Install-Imp.pkg', 'com.answerdotai.imp.installer', version=imp_version(),
        scripts=imp_dir/'install.sh', title='Imp', identity=identity, host_architectures='arm64',
        welcome='Installs Imp into ~/Applications and registers .impsh scripts. No administrator password is required.',
        conclusion='Installed Imp. You can now double-click .impsh files to run them.')
    return notarize(pkg, profile=profile) if profile else pkg


async def release_imp(
    body:str='', # Release notes markdown (empty uses GitHub auto-generated notes)
    profile:str=os.environ.get('NOTARY_PROFILE', 'notary-aai'), # Keychain profile for `xcrun notarytool` (None to skip notarization)
    pkg:bool=True, # Rebuild, sign, and notarize `Install-Imp.pkg` (False reuses an existing one if present)
    draft:bool=False, # Create as a draft release
    bump:bool=True, # Increment `impVersion` in `Sources/Imp/main.swift` after publishing (skipped when `draft=True`)
    part:int=2, # Version component to bump when `bump=True` (`0`=major, `1`=minor, `2`=patch)
    token:str=None # GitHub token (defaults to `ghapi` env lookup)
):
    "Build `Imp.app.zip` (and `Install-Imp.pkg`), publish the GitHub release `v<impVersion>`, and bump `impVersion`"
    from ghapi.all import GhApi
    _, zip_path = build_imp()
    pkg_path = build_imp_pkg(profile=profile) if pkg else imp_dir/'dist/Install-Imp.pkg'
    files = [zip_path, *([pkg_path] if pkg_path.exists() else [])]
    ver = imp_version()
    api = GhApi(owner='AnswerDotAI', repo='imp', token=token)
    res = await api.create_release(f'v{ver}', name=f'v{ver}', body=body, draft=draft, files=files,
        generate_release_notes=not body)
    if bump and not draft: bump_imp(part)
    return res
