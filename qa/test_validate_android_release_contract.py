#!/usr/bin/env python3
import pathlib
import tempfile
import unittest

import validate_android_release_contract as contract

REPO = pathlib.Path(__file__).resolve().parent.parent
BUILD_FILE = REPO / 'android' / 'app' / 'build.gradle.kts'
RULES_FILE = REPO / 'android' / 'app' / 'proguard-rules.pro'

PROGUARD_CALL = (
    'proguardFiles(\n'
    '                getDefaultProguardFile("proguard-android-optimize.txt"),\n'
    '                "proguard-rules.pro",\n'
    '            )'
)


class AndroidReleaseContractTest(unittest.TestCase):
    def setUp(self):
        self.build = BUILD_FILE.read_text(encoding='utf-8')
        self.rules = RULES_FILE.read_text(encoding='utf-8')

    def test_repo_config_passes(self):
        self.assertEqual(contract.validate(self.build, self.rules), [])
        self.assertEqual(contract.read_rules(BUILD_FILE), self.rules)

    def test_minify_without_proguard_files_fails(self):
        self.assertIn(PROGUARD_CALL, self.build)
        errors = contract.validate(self.build.replace(PROGUARD_CALL, ''), self.rules)
        self.assertTrue(any('proguardFiles' in e for e in errors), errors)

    def test_minify_without_rules_file_fails(self):
        errors = contract.validate(self.build, None)
        self.assertTrue(any('proguard-rules.pro' in e for e in errors), errors)
        with tempfile.TemporaryDirectory() as tmp:
            build = pathlib.Path(tmp) / 'build.gradle.kts'
            build.write_text(self.build, encoding='utf-8')
            self.assertIsNone(contract.read_rules(build))

    def test_missing_each_keep_rule_fails(self):
        for rule in ('-keep class go.** { *; }', '-keep class mobile.** { *; }'):
            with self.subTest(rule=rule):
                self.assertIn(rule, self.rules)
                errors = contract.validate(self.build, self.rules.replace(rule, ''))
                self.assertTrue(any(rule.split()[2] in e for e in errors), errors)

    def test_commented_keep_rule_does_not_count(self):
        rules = self.rules.replace('-keep class go.**', '# -keep class go.**')
        errors = contract.validate(self.build, rules)
        self.assertTrue(any('go.**' in e for e in errors), errors)

    def test_minify_disabled_fails(self):
        errors = contract.validate(
            self.build.replace('isMinifyEnabled = true', 'isMinifyEnabled = false'), self.rules
        )
        self.assertIn('release build must not explicitly disable minification', errors)
        self.assertIn('release build must enable minification', errors)

    def test_minify_only_outside_release_block_fails(self):
        # Moving minify + keep rules into the debug block must not satisfy the release contract.
        release = contract.release_block(self.build)
        self.assertIsNotNone(release)
        moved = self.build.replace(release, '\n        ')
        moved = moved.replace('buildTypes {', 'buildTypes {\n        debug {' + release + '}', 1)
        errors = contract.validate(moved, self.rules)
        self.assertIn('release build must enable minification', errors)

    def test_commented_minify_does_not_count(self):
        errors = contract.validate(
            self.build.replace('isMinifyEnabled = true', '// isMinifyEnabled = true'), self.rules
        )
        self.assertIn('release build must enable minification', errors)

    def test_missing_release_block_fails(self):
        errors = contract.validate(self.build.replace('release {', 'staging {', 1), self.rules)
        self.assertIn('buildTypes must declare a release { ... } block', errors)

    def test_release_block_extraction(self):
        release = contract.release_block(self.build)
        self.assertIn('isMinifyEnabled = true', release)
        self.assertIn('proguardFiles(', release)
        self.assertNotIn('compileOptions', release)


if __name__ == '__main__':
    unittest.main()
