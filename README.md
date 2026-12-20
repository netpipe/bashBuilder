# BashBuilder
a build system for mac,linux,windows that runs on bash 3.2+

bb init            # autoscan, generate Build.sh + bb.conf + bb.policy
bb doctor          # env check + self-scan
bb                 # build everything, -j$(nproc)
bb app -p debug -v # one target, debug profile, show commands
bb explain app     # why is this dirty?
bb test
bb graph --dot | dot -Tsvg > g.svg
bb scan            # lint every shell script, execute nothing
bb ninja && ninja  # hand the graph to Ninja
bb run app

auditing codes that it checks for sofar
BB001,rm targeting /", "/*", "$HOME", "~", "/etc", "/usr", "/Users", …"
BB010,rm -rf $BUILD/ — unquoted expansion; empty var ⇒ rm -rf /
BB011,rm escaping via ..
BB013,rm -rf *
BB020,mkfs*", "fdisk", "parted", "diskutil", "dd of=/dev/…", "shred", "`format`
BB021,shutdown", "reboot", "halt", "init 0", "systemctl stop/mask
BB023,sudo / doas in a build script
BB025,curl … | sh
BB026,eval", "${!var}", "base64 -d — flagged as unscannable", not ""safe"""
BB027,fork bomb

for adding to Build.sh file after bb init
    SOURCES|SRCS     
    HEADERS
    DEPS|DEPENDS
    ORDER_DEPS
    INCLUDES
    EXPORT_INCLUDES
    DEFINES
    FLAGS
    OUTPUTS|OUT
    CMD
    TYPE
    ALWAYS