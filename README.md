# verify-ansible-collections

Compare the Ansible collections installed on a machine with the Git tag they were
released from.

Written after the December 2026
[Ansible Galaxy security incident](https://forum.ansible.com/t/galaxy-ansible-com-currently-down/47041),
to check local copies without relying on Galaxy. It is a single POSIX shell script
that needs only `git` and standard tools. It never modifies your files and never
contacts Galaxy.

## Usage

Read the script first, then run it:

```shell
sh verify-ansible-collections.sh
```

Only check what changed since a date, and trust an additional publisher:

```shell
sh verify-ansible-collections.sh --since 2026-12-07 --trust https://github.com/manala/
```

| Option | Effect |
|---|---|
| `--since YYYY-MM-DD` | Only check collections changed since that date |
| `--trust URL_PREFIX` | Also trust repositories under this `https://` prefix |
| `--pin NAME:VERSION=COMMIT` | Require the tag to point to this full commit |
| `--skip NAME` | Do not check this collection, for example an internal one |

By default it searches your home directory and `/usr/share/ansible`. Pass
directories as arguments to search elsewhere; they replace the defaults.

## Results

| Result | Meaning |
|---|---|
| `OK` | Every installed file matches the tag of a trusted repository |
| `MISMATCH` | A file was changed or added |
| `REVIEW` | Could not be verified: untrusted or missing repository, unusual layout |
| `FAILED` | The comparison could not be completed |

The exit status is `0` when no difference was found, `1` when something needs a
review or the search was incomplete, and `2` for a usage or setup error.

**`MISMATCH` is not proof of tampering.** Some publishers change files at build
time, such as release notes. Keep the files and look at the difference before
deleting or reinstalling anything.

**Why `REVIEW`?** A collection declares its own repository, so a malicious one could
point to a repository its author controls. Only `ansible-collections`, `ansible`,
`containers` and OpenStack are trusted by default. Use `--trust` for publishers you
know.

## Limits

`OK` means "identical to the Git tag", nothing more. The script does not detect:

- a compromised upstream repository, or a tag moved before you ran it (see `--pin`);
- malicious compiled Python in `__pycache__`: such files are counted, not verified.
  Python recreates them, so deleting them is safe;
- files missing from the installed copy;
- standalone roles, container images, and directories it was not asked to search.

## Tests

```shell
sh tests/run.sh
```

The tests build harmless tampered collections in a temporary directory and check
that each one is reported.

## License

[MIT](LICENSE)
