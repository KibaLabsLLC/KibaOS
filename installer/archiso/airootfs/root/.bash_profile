# The live console.
#
# The installer is started by kibaos-installer-autostart.service, from the
# boot entry that was chosen. This profile only makes the prompt plain and
# puts the installer programs on the path, so somebody who drops to a shell
# can run them by name.
export PS1='[KibaOS live] \w # '
export PATH="/usr/local/sbin:/usr/local/bin:/usr/bin"
