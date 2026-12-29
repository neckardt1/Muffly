set -eu
umask 022
export DEBIAN_FRONTEND=noninteractive
# No mounted volume, API token, database credentials or account identity.
apt-get -qq -o Acquire::Retries=2 update
apt-get -qq -o Acquire::Retries=2 install -y --no-install-recommends openssh-server python3 darktable clinfo ocl-icd-libopencl1 libheif-plugin-libde265 libheif-plugin-x265 libheif-examples libimage-exiftool-perl
mkdir -p /run/sshd /etc/OpenCL/vendors
if ! test -s /etc/OpenCL/vendors/nvidia.icd; then
  echo libnvidia-opencl.so.1 >/etc/OpenCL/vendors/nvidia.icd
fi
dpkg-query -W darktable | grep -q '5[.]4[.]1'
clinfo -l | grep -q 'NVIDIA RTX A5000'
useradd -m -s /bin/sh renderphoto
echo 'ENCODER_CODE' | base64 -d >/opt/heic.py
echo 'RENDER_CODE' | base64 -d >/opt/render.py
umask 077
mkdir /home/renderphoto/.ssh
echo 'restrict RENDER_PUBLIC' >/home/renderphoto/.ssh/authorized_keys
chown -R renderphoto:renderphoto /home/renderphoto/.ssh
ssh-keygen -q -t ed25519 -N '' -f /run/photo-host
cat >/run/photo-sshd <<'SSHD'
Port 2222
HostKey /run/photo-host
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM yes
PermitRootLogin no
AllowUsers renderphoto
DisableForwarding yes
PermitTTY no
ForceCommand /usr/bin/python3 -I /opt/render.py
SSHD
/usr/sbin/sshd -t -f /run/photo-sshd
cp /run/photo-host.pub /run/photo-ready
exec /usr/sbin/sshd -D -e -f /run/photo-sshd
