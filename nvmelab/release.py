"""'lab release-test': test scripts/release.sh of the maintenance branches
(libnvme 1.x, nvme-cli 2.x) from start to end, without a real release.

Both trees come from 'lab sync' (it brings the tags, they are needed).
In a container of the CI host with a stub gpg and bare repositories as
remotes, release/release-test.sh checks that the failure cases leave the
tree as it was, releases the next libnvme, releases the next nvme-cli
with it, and builds the static binary. The synced trees are mounted read
only; nothing is left behind.
"""

from . import ci, config, remote, sync
from .config import ConfigError

SCRIPT = config.REPO / 'release' / 'release-test.sh'


def docker_argv(libnvme, cli=None, image='debian', docs=True, script=None):
    """docker argv; the script goes in as an argument, stdin stays free."""
    argv = ['docker', 'run', '--rm', '--network', 'host',
            '-v', f'{sync.scratch_dir(libnvme)}:/trees/libnvme:ro']
    if cli:
        argv += ['-v', f'{sync.scratch_dir(cli)}:/trees/nvme-cli:ro']
    if not docs:
        argv += ['-e', 'NO_DOCS=1']
    if script is None:
        script = SCRIPT.read_text(encoding='utf-8')
    return argv + [ci.image_ref(image), 'bash', '-c', script,
                   'release-test']


def run(cfg, host, libnvme, cli=None, image='debian', docs=True):
    # docker would create a missing directory
    for name in filter(None, (libnvme, cli)):
        d = sync.scratch_dir(name)
        if remote.run(cfg, host, ['test', '-d', f'{d}/.git']).returncode:
            raise ConfigError(f'no tree {d} on {host.name} (lab sync)')
    return remote.run(cfg, host, docker_argv(libnvme, cli, image,
                                             docs)).returncode
