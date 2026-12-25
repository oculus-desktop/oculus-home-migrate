project(
    'oculus-home-migrate',
    'vala', 'c',
    version: '27.0',
    meson_version: '>= 0.61'
)

prefix = get_option('prefix')
libexecdir = prefix / get_option('libexecdir')
libdir = prefix / get_option('libdir')

add_project_arguments('-D_GNU_SOURCE', language: 'c')

valac = meson.get_compiler('vala')
dependencies = [
    dependency('glib-2.0'),
    dependency('gobject-2.0'),
    dependency('gio-2.0'),
    dependency('json-glib-1.0'),
    dependency('sqlite3'),
    valac.find_library('posix'),
    # sys.c and its bindings (src/sys.vapi)
    valac.find_library('sys', dirs: meson.current_source_dir() / 'src', has_headers: []),
]
include = include_directories('src')

# What the service and its test share
core = files('src/migrate.vala', 'src/mover.vala', 'src/sys.c')

service = executable(
    'oculus-home-migrate',
    'src/main.vala', core,
    include_directories: include,
    dependencies: dependencies,
    install: true,
    install_dir: libexecdir
)

test(
    'gate',
    executable(
        'test-gate',
        'tests/test-gate.vala', core,
        include_directories: include,
        dependencies: dependencies
    )
)

test(
    'move',
    executable(
        'test-move',
        'tests/test-move.vala', core,
        include_directories: include,
        dependencies: dependencies,
        build_by_default: false
    ),
    args: [service],
    depends: service,
    # Not /tmp: where that is a labelled overlay, as in a container, files can't be given their labels again
    env: ['TMPDIR=' + meson.current_build_dir()],
    timeout: 300
)

shared_module(
    'pam_oculus_home_migrate',
    'src/pam_oculus_home_migrate.c',
    name_prefix: '',
    dependencies: meson.get_compiler('c').find_library('pam'),
    link_args: ['-Wl,-z,relro,-z,now'],
    install: true,
    install_dir: libdir / 'security'
)

install_data(
    'data/oculus-home-migrate.socket',
    'data/oculus-home-migrate@.service',
    'data/oculus-home-migrate-recover.service',
    install_dir: prefix / 'lib' / 'systemd' / 'system'
)
