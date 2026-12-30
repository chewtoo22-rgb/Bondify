#!/usr/bin/env python3
"""Static, fail-closed checks for Bondify's Android release configuration."""
from __future__ import annotations

import re
import sys
from pathlib import Path

RULES_FILE = 'proguard-rules.pro'
# gomobile's JNI bridge looks these classes up by name from native code, so a minified
# release build without them can be stripped/renamed by R8 and crash at runtime.
REQUIRED_KEEP_RULES = {
    'go.**': re.compile(r'^\s*-keep\s+class\s+go\.\*\*\s*\{\s*\*;\s*\}\s*$', re.MULTILINE),
    'mobile.**': re.compile(r'^\s*-keep\s+class\s+mobile\.\*\*\s*\{\s*\*;\s*\}\s*$', re.MULTILINE),
}
PROGUARD_FILES = re.compile(
    r'proguardFiles\(\s*getDefaultProguardFile\(\s*"proguard-android-optimize\.txt"\s*\)\s*,'
    r'\s*"' + re.escape(RULES_FILE) + r'"\s*,?\s*\)'
)

REQUIRED = {
    'namespace': 'dev.bondify.app',
    'applicationId': 'dev.bondify.app',
    'compileSdk': 34,
    'minSdk': 24,
    'targetSdk': 34,
}


def validate_keep_rules(rules_text: str | None) -> list[str]:
    if rules_text is None:
        return [f'minified release build needs {RULES_FILE} next to build.gradle.kts']
    return [
        f'{RULES_FILE} must keep gomobile bridge classes: -keep class {name} {{ *; }}'
        for name, pattern in REQUIRED_KEEP_RULES.items()
        if not pattern.search(rules_text)
    ]


def block_body(text: str, header: str) -> str | None:
    """Return the text between the braces of the first `<header> {` block, or None."""
    match = re.search(r'(?<![\w.])' + re.escape(header) + r'\s*\{', text)
    if not match:
        return None
    depth, start = 1, match.end()
    for i in range(start, len(text)):
        if text[i] == '{':
            depth += 1
        elif text[i] == '}':
            depth -= 1
            if depth == 0:
                return text[start:i]
    return None


def release_block(text: str) -> str | None:
    build_types = block_body(text, 'buildTypes')
    return None if build_types is None else block_body(build_types, 'release')


def validate(text: str, rules_text: str | None = None) -> list[str]:
    errors: list[str] = []
    for key, expected in REQUIRED.items():
        if key in {'namespace', 'applicationId'}:
            pattern = rf'{key}\s*=\s*"([^"]+)"'
            match = re.search(pattern, text)
            if not match or match.group(1) != expected:
                errors.append(f'{key} must be {expected!r}')
        else:
            pattern = rf'{key}\s*=\s*(\d+)'
            match = re.search(pattern, text)
            if not match or int(match.group(1)) != expected:
                errors.append(f'{key} must be {expected}')

    if 'implementation(files("libs/bondifymobile.aar"))' not in text:
        errors.append('release config must consume bondifymobile.aar')
    if 'dependsOn(generateMobileAar)' not in text:
        errors.append('preBuild must depend on generateMobileAar')
    if 'ANDROID_NDK_HOME' not in text:
        errors.append('AAR generation must fail closed when ANDROID_NDK_HOME is absent')
    # Check the release block itself: minify enabled in another build type (or anywhere else
    # in the file) must not satisfy the release contract.
    release = release_block(text)
    if release is None:
        errors.append('buildTypes must declare a release { ... } block')
        release = ''
    if re.search(r'isMinifyEnabled\s*=\s*false', release):
        errors.append('release build must not explicitly disable minification')
    if not re.search(r'^\s*isMinifyEnabled\s*=\s*true\s*$', release, re.MULTILINE):
        errors.append('release build must enable minification')
    else:
        # Minify without the gomobile keep rules is the failure mode this gate exists for.
        if not PROGUARD_FILES.search(release):
            errors.append(
                'minified release build must use proguardFiles(getDefaultProguardFile('
                f'"proguard-android-optimize.txt"), "{RULES_FILE}")'
            )
        errors.extend(validate_keep_rules(rules_text))
    return errors


def read_rules(build_file: Path) -> str | None:
    rules = build_file.parent / RULES_FILE
    if not rules.is_file() or rules.is_symlink():
        return None
    return rules.read_text(encoding='utf-8')


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print('usage: validate_android_release_contract.py <build.gradle.kts>', file=sys.stderr)
        return 2
    path = Path(argv[1])
    if not path.is_file() or path.is_symlink():
        print('build file must be a regular non-symlink file', file=sys.stderr)
        return 1
    errors = validate(path.read_text(encoding='utf-8'), read_rules(path))
    if errors:
        for error in errors:
            print(f'ERROR: {error}', file=sys.stderr)
        return 1
    print('Android release contract: PASS')
    return 0


if __name__ == '__main__':
    raise SystemExit(main(sys.argv))
