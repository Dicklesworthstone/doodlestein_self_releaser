#!/usr/bin/env python3
"""Exercise full production signing module; no fake cryptographic success.

Small byte fixtures test inventory admission, not compiler/ABI provenance.
Cryptographic lifecycle tests invoke genuine Minisign or explicitly skip.
"""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
MODULE = Path(os.environ.get('DSR_TEST_SIGNING_MODULE', ROOT / 'src/signing.sh'))
BASH = os.environ.get('DSR_TEST_BASH', 'bash')


def sha(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


class SigningContext(unittest.TestCase):
    def setUp(self):
        self.work = tempfile.TemporaryDirectory(prefix='dsr-sign-context-test-')
        self.addCleanup(self.work.cleanup)
        self.root = Path(self.work.name)
        self.out = self.root / 'release with spaces'
        self.out.mkdir()
        self.payload = self.out / 'sbh_linux_amd64'
        self.companion = self.out / 'sbh_darwin_arm64'
        self.payload.write_bytes(b'linux payload bytes')
        self.companion.write_bytes(b'apple silicon payload bytes')
        self.manifest = self.out / 'sbh-v1.2.3-manifest.json'
        self.body = dict(tool='sbh', version='v1.2.3', status='success',
                         build_purpose='release', publishable=True,
                         source=dict(git_sha='a'*40), artifacts=[
                             dict(name=p.name, target=t, sha256=sha(p), size_bytes=p.stat().st_size)
                             for p, t in [(self.payload, 'linux/amd64'), (self.companion, 'darwin/arm64')]])
        self.save()

    def save(self):
        self.manifest.write_text(json.dumps(self.body) + '\n')

    def call(self, code, *args, expected=0, env=None):
        result = subprocess.run([BASH, '-c', 'set -uo pipefail; source "$1"; shift; ' + code,
                                 '_', str(MODULE), *map(str,args)], text=True,
                                capture_output=True, timeout=30, env=env)
        self.assertEqual(result.returncode, expected, result.stderr)
        return result

    def snapshot(self, *paths):
        return self.call('_signing_release_manifest_snapshot "$@"', *(paths or [self.payload])).stdout.strip()

    def check(self, frozen, expected=0, *paths):
        return self.call('_signing_release_snapshot_matches "$@"', frozen, *(paths or [self.payload]), expected=expected)

    def test_unchanged_snapshot_retains_exact_manifest_name_and_bytes(self):
        frozen = self.snapshot()
        self.assertEqual(json.loads(frozen), [dict(manifest=str(self.manifest), sha256=sha(self.manifest))])
        self.check(frozen)

    def test_current_predicate_alone_accepts_changed_source_but_snapshot_refuses(self):
        frozen = self.snapshot()
        self.body['source']['git_sha'] = 'b'*40
        self.save()
        self.call('_signing_release_preflight "$@"', self.payload)
        self.check(frozen, 4)

    def test_same_payload_bytes_do_not_permit_target_identity_change(self):
        frozen = self.snapshot()
        self.body['artifacts'][0]['target'] = 'darwin/amd64'
        self.save()
        self.call('_signing_release_preflight "$@"', self.payload)
        self.check(frozen, 4)

    def test_disappearing_manifest_does_not_turn_release_into_generic_signing(self):
        frozen = self.snapshot()
        self.manifest.rename(self.root / 'retained-manifest.json')
        self.call('_signing_release_preflight "$@"', self.payload)
        self.check(frozen, 4)

    def test_manifest_rename_is_not_an_equivalent_selection(self):
        frozen = self.snapshot()
        self.manifest.rename(self.out / 'other-manifest.json')
        self.call('_signing_release_preflight "$@"', self.payload)
        self.check(frozen, 4)

    def test_additional_consistent_manifest_changes_the_selected_set(self):
        frozen = self.snapshot()
        shutil.copy2(self.manifest, self.out / 'other-manifest.json')
        self.call('_signing_release_preflight "$@"', self.payload)
        self.check(frozen, 4)

    def test_consistent_subset_after_removing_unselected_payload_still_refuses(self):
        frozen = self.snapshot()
        self.companion.rename(self.root / 'retained-arm64')
        self.body['artifacts'] = self.body['artifacts'][:1]
        self.save()
        self.call('_signing_release_preflight "$@"', self.payload)
        self.check(frozen, 4)

    def test_payload_mutation_refuses_without_reselecting_manifest(self):
        frozen = self.snapshot()
        self.companion.write_bytes(b'mutation')
        self.check(frozen,4)

    def test_duplicate_paths_and_reversed_inputs_have_one_context(self):
        self.assertEqual(self.snapshot(self.payload,self.companion,self.payload),
                         self.snapshot(self.companion,self.payload))

    def test_manifest_snapshot_order_is_stable(self):
        other = self.out / 'first-manifest.json'
        shutil.copy2(self.manifest,other)
        frozen = self.snapshot()
        rows = json.loads(frozen)
        self.assertEqual(rows, sorted(rows,key=lambda r:r['manifest']))
        self.check(frozen)

    def test_multiple_directories_are_independently_bound(self):
        second = self.root / 'second'
        shutil.copytree(self.out,second)
        selected = second / self.payload.name
        frozen = self.snapshot(self.payload,selected)
        self.assertEqual(len(json.loads(frozen)),2)
        self.assertEqual(frozen,self.snapshot(selected,self.payload))
        (second / self.manifest.name).rename(self.root / 'removed.json')
        self.check(frozen,4,self.payload,selected)

    def test_generic_signing_without_manifest_retains_empty_context(self):
        self.manifest.rename(self.root / 'retained.json')
        frozen = self.snapshot()
        self.assertEqual(frozen,'[]')
        self.check(frozen)

    def test_new_manifest_cannot_appear_during_generic_signing(self):
        stored=self.root/'retained.json'
        self.manifest.rename(stored)
        frozen=self.snapshot()
        stored.rename(self.manifest)
        self.check(frozen,4)

    def test_symlink_manifest_is_rejected(self):
        stored=self.root/'retained.json'
        self.manifest.rename(stored)
        self.manifest.symlink_to(stored)
        self.call('_signing_release_manifest_snapshot "$@"',self.payload,expected=4)

    def test_broken_manifest_symlink_is_rejected(self):
        self.manifest.rename(self.root/'retained.json')
        self.manifest.symlink_to(self.root/'missing')
        self.call('_signing_release_manifest_snapshot "$@"',self.payload,expected=4)

    def test_manifest_directory_is_rejected(self):
        self.manifest.rename(self.root/'retained.json')
        self.manifest.mkdir()
        self.call('_signing_release_manifest_snapshot "$@"',self.payload,expected=4)

    def test_inherited_glob_options_cannot_hide_context(self):
        frozen=self.snapshot()
        actual=self.call('GLOBIGNORE="*"; set -f; shopt -s failglob; _signing_release_manifest_snapshot "$@"',self.payload)
        self.assertEqual(actual.stdout.strip(),frozen)

    def test_failed_enumeration_is_not_empty_context(self):
        result=self.call('find() { printf "INJECTED_FIND_FAILURE\\n" >&2; return 13; }; '
                         '_signing_release_manifest_snapshot "$@"',self.payload,expected=4)
        self.assertIn('INJECTED_FIND_FAILURE',result.stderr)
        self.assertEqual(result.stdout,'')

    def test_helper_does_not_change_caller_traps_or_shell_flags(self):
        self.call('before=$(set +o; trap -p); _signing_release_manifest_snapshot "$@" >/dev/null || exit; '
                  'after=$(set +o; trap -p); [[ "$before" == "$after" ]]',self.payload)

    def test_snapshot_validation_removes_only_own_private_staging(self):
        temp=self.root/'scratch'; temp.mkdir()
        keep=temp/'keep'; keep.write_text('unrelated')
        self.call('_signing_release_manifest_snapshot "$@"',self.payload,env=dict(os.environ,TMPDIR=str(temp)))
        self.assertEqual(list(temp.iterdir()),[keep])

    def test_explicit_admission_accepts_separate_nonstandard_manifest(self):
        stored=self.root/'inventory.json'
        self.manifest.rename(stored)
        self.call('signing_validate_release_inventory "$@"',stored,self.out,sha(stored))
        self.companion.rename(self.root/'retained-arm64')
        self.call('signing_validate_release_inventory "$@"',stored,self.out,sha(stored),expected=4)

    def test_explicit_admission_requires_frozen_digest(self):
        self.call('signing_validate_release_inventory "$@"',self.manifest,self.out,'0'*64,expected=4)

    def aggregate_bytes(self):
        return ''.join(sorted(row['sha256'] + '  ' + row['name'] + '\n'
                              for row in self.body['artifacts'])).encode()

    def test_all_conventional_aggregates_bind_the_complete_inventory(self):
        expected = self.aggregate_bytes()
        for name in ('SHA256SUMS', 'SHA256SUMS.txt', 'checksums.txt'):
            with self.subTest(name=name):
                path = self.out / name
                path.write_bytes(expected)
                frozen = self.snapshot()
                self.check(frozen)
                self.assertEqual(path.read_bytes(), expected)

    def test_legacy_aggregate_does_not_require_canonical_basename(self):
        for name in ('SHA256SUMS.txt', 'checksums.txt'):
            with self.subTest(name=name):
                (self.out / name).write_bytes(self.aggregate_bytes())
                self.snapshot()
                self.assertFalse((self.out / 'SHA256SUMS').exists())

    def test_each_aggregate_requires_complete_unique_matching_rows(self):
        correct = self.aggregate_bytes()
        lines = correct.splitlines(keepends=True)
        malformed = {
            'empty': b'', 'partial': lines[0], 'duplicate': correct + lines[0],
            'wrong hash': b'0' * 64 + lines[0][64:] + lines[1],
            'extra payload': correct + b'0' * 64 + b'  undeclared.bin\n',
            'malformed': b'not a checksum inventory\n',
        }
        for name in ('SHA256SUMS', 'SHA256SUMS.txt', 'checksums.txt'):
            (self.out / name).write_bytes(correct)
        frozen = self.snapshot()
        for name in ('SHA256SUMS', 'SHA256SUMS.txt', 'checksums.txt'):
            path = self.out / name
            for fault, value in malformed.items():
                with self.subTest(name=name, fault=fault):
                    path.write_bytes(value)
                    try:
                        self.check(frozen, 4)
                        self.assertEqual(path.read_bytes(), value)
                    finally:
                        path.write_bytes(correct)

    def test_linked_and_nonfile_aggregates_cannot_authorize_payloads(self):
        for name in ('SHA256SUMS', 'SHA256SUMS.txt', 'checksums.txt'):
            with self.subTest(name=name):
                held = self.root / ('held-' + name)
                held.write_bytes(self.aggregate_bytes())
                path = self.out / name
                path.symlink_to(held)
                self.call('_signing_release_manifest_snapshot "$@"', self.payload, expected=4)
                path.rename(self.root / ('retained-link-' + name))
                path.mkdir()
                self.call('_signing_release_manifest_snapshot "$@"', self.payload, expected=4)
                path.rename(self.root / ('retained-directory-' + name))

    def test_manifest_owned_legacy_basename_retains_payload_role(self):
        for name in ('SHA256SUMS.txt', 'checksums.txt'):
            with self.subTest(name=name):
                path = self.out / name
                path.write_bytes(b'explicitly selected runtime data, not a checksum inventory\n')
                self.body['artifacts'].append(dict(name=name, target='additional',
                                                   sha256=sha(path), size_bytes=path.stat().st_size))
                self.save()
                (self.out / 'SHA256SUMS').write_bytes(self.aggregate_bytes())
                self.snapshot()

    def test_checksum_prefix_is_not_an_unowned_payload_exemption(self):
        for name in ('SHA256SUMS.NOTICE', 'SHA256SUMS.txt.extra', 'Checksums.txt', 'checksums.json'):
            with self.subTest(name=name):
                path = self.out / name
                path.write_bytes(self.aggregate_bytes())
                self.call('_signing_release_manifest_snapshot "$@"', self.payload, expected=4)
                path.rename(self.root / ('retained-' + name))

    # GH #18: strict preflight lists every public build-manifest name
    # (release_contract.build_manifest_assets) in SHA256SUMS. Those rows name
    # exact copies of the frozen manifest, so publication admission must accept
    # them without letting the manifest digest authorize anything else.
    def aggregate_with_manifest_names(self, *names):
        digest = sha(self.manifest)
        return self.aggregate_bytes() + ''.join(digest + '  ' + name + '\n' for name in names).encode()

    def admit(self, expected=0):
        return self.call('signing_validate_release_inventory "$@"', self.manifest, self.out,
                         sha(self.manifest), expected=expected)

    def test_public_build_manifest_names_in_aggregates_are_admitted(self):
        # Configuration admits .json basenames in any case (ascii_downcase),
        # so the inventory guard must too.
        for alias in ('ee-v1.2.3-manifest.json', 'ee.json', 'EE-PUBLIC.JSON'):
            for aggregate in ('SHA256SUMS', 'SHA256SUMS.txt', 'checksums.txt'):
                with self.subTest(alias=alias, aggregate=aggregate):
                    copy = self.out / alias
                    copy.write_bytes(self.manifest.read_bytes())
                    path = self.out / aggregate
                    path.write_bytes(self.aggregate_with_manifest_names(self.manifest.name, alias))
                    before = {p.name: p.read_bytes() for p in self.out.iterdir()}
                    self.admit()
                    self.snapshot()
                    self.assertEqual({p.name: p.read_bytes() for p in self.out.iterdir()}, before)
                    path.rename(self.root / ('retained-' + alias + '-' + aggregate))
                    copy.rename(self.root / ('retained-copy-' + alias + '-' + aggregate))

    def test_upload_membership_admits_exactly_the_configurable_manifest_names(self):
        # The uploader's membership check must admit an exact manifest copy under
        # every name configuration accepts (.json in any case, GH #18), and no other.
        github = ROOT / 'src/github.sh'
        for name, admitted in (('ee-v1.2.3-manifest.json', True), ('EE-PUBLIC.JSON', True),
                               ('ee-not-public.exe', False)):
            with self.subTest(name=name):
                copy = self.out / name
                copy.write_bytes(self.manifest.read_bytes())
                result = subprocess.run(
                    [BASH, '-c', 'set -uo pipefail; source "$1"; source "$2"; shift 2; '
                                 '_gh_manifest_has_upload_name "$@"',
                     '_', str(MODULE), str(github), str(self.manifest), name, str(copy), sha(copy)],
                    text=True, capture_output=True, timeout=30)
                self.assertEqual(result.returncode == 0, admitted, result.stderr)
                copy.rename(self.root / ('retained-upload-' + name))

    def test_public_build_manifest_names_cannot_authorize_other_bytes(self):
        alias = 'ee-v1.2.3-manifest.json'
        copy = self.out / alias
        aggregate = self.out / 'SHA256SUMS'
        cases = {
            'substituted copy': lambda: copy.write_bytes(b'{"forged":true}\n'),
            'absent copy': lambda: None,
            'linked copy': lambda: copy.symlink_to(self.manifest),
            'duplicate row': lambda: (copy.write_bytes(self.manifest.read_bytes()),
                                      aggregate.write_bytes(self.aggregate_with_manifest_names(alias, alias))),
            'payload omitted': lambda: (copy.write_bytes(self.manifest.read_bytes()),
                                        aggregate.write_bytes(self.aggregate_with_manifest_names(alias)
                                                              .replace(self.aggregate_bytes().splitlines(True)[0], b''))),
            'manifest digest on an undeclared payload name': lambda: (
                copy.write_bytes(self.manifest.read_bytes()),
                aggregate.write_bytes(self.aggregate_with_manifest_names(alias, 'undeclared.bin'))),
        }
        for fault, arrange in cases.items():
            with self.subTest(fault=fault):
                aggregate.write_bytes(self.aggregate_with_manifest_names(alias))
                arrange()
                self.admit(expected=4)
                retained = self.root / ('retained-' + fault.replace(' ', '-'))
                retained.mkdir()
                for path in (copy, aggregate):
                    if path.exists() or path.is_symlink():
                        path.rename(retained / path.name)
        stray = self.out / 'ee.json'
        stray.write_bytes(b'{"not":"the manifest"}\n')
        self.admit(expected=4)
        stray.rename(self.root / 'retained-stray-ee.json')
        # Public manifest names are .json basenames; manifest bytes under any
        # other name are not admitted, neither as a file nor as an aggregate row.
        for name in ('app.exe', 'ee-manifest'):
            with self.subTest(non_json=name):
                copy = self.out / name
                copy.write_bytes(self.manifest.read_bytes())
                self.admit(expected=4)
                aggregate.write_bytes(self.aggregate_with_manifest_names(name))
                self.admit(expected=4)
                retained = self.root / ('retained-non-json-' + name)
                retained.mkdir()
                for path in (copy, aggregate):
                    path.rename(retained / path.name)

    def test_public_entrypoints_validate_before_private_key_use(self):
        self.companion.rename(self.root/'retained-arm64')
        for function in ('signing_sign','signing_sign_batch'):
            with self.subTest(function=function):
                result=self.call('signing_require_minisign() { printf "UNEXPECTED_KEY_USE\\n" >&2; return 3; }; '
                                 + function + ' "$@"',self.payload,expected=4)
                self.assertNotIn('UNEXPECTED_KEY_USE',result.stderr)

    def make_key(self):
        key=self.root/'key'; public=self.root/'minisign.pub'
        subprocess.run(['minisign','-G','-W','-s',str(key),'-p',str(public)],check=True,capture_output=True,timeout=20)
        return dict(os.environ,DSR_CONFIG_DIR=str(self.root),DSR_MINISIGN_KEY=str(key),
                    CONTEXT_MANIFEST=str(self.manifest),CONTEXT_ROOT=str(self.root))

    @unittest.skipUnless(shutil.which('minisign'),'real Minisign unavailable')
    def test_real_batch_refuses_consistent_manifest_mutation_before_publication(self):
        env=self.make_key()
        result=self.call(r'''minisign() {
    command minisign "$@" || return $?
    if [[ "${1:-}" == -S ]]; then
        jq '.source.git_sha=("b"*40)' "$CONTEXT_MANIFEST" > "$CONTEXT_ROOT/changed.json" || return
        mv "$CONTEXT_ROOT/changed.json" "$CONTEXT_MANIFEST"
    fi
}; signing_sign_batch "$@"''',self.payload,env=env,expected=4)
        self.assertIn('manifest set or bytes changed',result.stderr)
        self.assertFalse(list(self.out.glob('*.minisig')))

    @unittest.skipUnless(shutil.which('minisign'),'real Minisign unavailable')
    def test_real_batch_refuses_manifest_disappearance_before_publication(self):
        env=self.make_key()
        self.call(r'''minisign() {
    command minisign "$@" || return $?
    if [[ "${1:-}" == -S && -f "$CONTEXT_MANIFEST" ]]; then
        mv "$CONTEXT_MANIFEST" "$CONTEXT_ROOT/retained.json"
    fi
}; signing_sign_batch "$@"''',self.payload,env=env,expected=4)
        self.assertFalse(list(self.out.glob('*.minisig')))

    @unittest.skipUnless(shutil.which('minisign'),'real Minisign unavailable')
    def test_real_retained_batch_refuses_manifest_switch_during_verification(self):
        env=self.make_key()
        self.call('signing_sign_batch "$@"',self.payload,env=env)
        signature=Path(str(self.payload)+'.minisig'); before=signature.read_bytes()
        self.call(r'''minisign() {
    command minisign "$@" || return $?
    if [[ "${1:-}" == -V ]]; then
        jq '.source.git_sha=("b"*40)' "$CONTEXT_MANIFEST" > "$CONTEXT_ROOT/changed.json" || return
        mv "$CONTEXT_ROOT/changed.json" "$CONTEXT_MANIFEST"
    fi
}; signing_sign_batch "$@"''',self.payload,env=env,expected=4)
        self.assertEqual(before,signature.read_bytes())

    @unittest.skipUnless(shutil.which('minisign'),'real Minisign unavailable')
    def test_real_unchanged_batch_signs_and_reuses_byte_identical_proofs(self):
        env=self.make_key()
        self.call('signing_sign_batch "$@"',self.payload,self.companion,self.manifest,env=env)
        signatures={p.name:p.read_bytes() for p in self.out.glob('*.minisig')}
        self.assertEqual(len(signatures),3)
        self.call('signing_sign_batch "$@"',self.companion,self.manifest,self.payload,env=env)
        self.assertEqual(signatures,{p.name:p.read_bytes() for p in self.out.glob('*.minisig')})
        for p in (self.payload,self.companion,self.manifest):
            self.call('signing_verify "$@"',p,env=env)


if __name__ == '__main__':
    unittest.main(verbosity=2)
