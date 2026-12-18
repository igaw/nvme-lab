"""'lab cp': copy files to or from a host with scp, with the lab's key.

HOST:PATH is a path on a host of lab.toml, anything else a local one.
A relative PATH starts in the login's home directory, as with scp.
"""

from . import remote
from .config import ConfigError


def location(cfg, arg):
    """(the scp argument for ARG, whether it is on a host)."""
    name, colon, path = arg.partition(':')
    # As scp does it: './a:b' is a local file.
    if not colon or '/' in name:
        return arg, False
    return f'{cfg.host(name).login}:{path}', True


def argv(cfg, paths, recursive=False):
    """argv of scp for PATHS, the last one the destination."""
    if len(paths) < 2:
        raise ConfigError('a source and a destination needed '
                          '(lab cp SRC... DST)')
    locations = [location(cfg, p) for p in paths]
    *sources, dest = [remote_side for _, remote_side in locations]
    if any(s == dest for s in sources):
        raise ConfigError('either the sources or the destination are '
                          'HOST:PATH')
    return (['scp', '-q', *remote.ssh_options(cfg)]
            + (['-r'] if recursive else [])
            + ['--', *[p for p, _ in locations]])
