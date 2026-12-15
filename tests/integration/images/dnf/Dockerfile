# The dnf targets: `BASE` is Fedora (dnf5) or Rocky Linux (dnf4), systemd as PID 1. Nothing here asks
# for Python; Rocky has the one its dnf is written in, and Fedora has none.
#
# The running target installs from a repository in the image and from nowhere else, the
# distribution's repositories being disabled, so a test needs no network and no mirror can fail it.
ARG BASE
FROM ${BASE} AS base

ENV container=docker

RUN dnf -y upgrade \
 && dnf -y install systemd dbus openssh-server sudo iproute hostname procps-ng \
 && rm -f /usr/lib/systemd/system/multi-user.target.wants/* \
      /etc/systemd/system/*.wants/* \
      /usr/lib/systemd/system/local-fs.target.wants/* \
      /usr/lib/systemd/system/sockets.target.wants/*udev* \
      /usr/lib/systemd/system/sockets.target.wants/*initctl* \
      /usr/lib/systemd/system/sysinit.target.wants/systemd-tmpfiles-setup* \
      /usr/lib/systemd/system/systemd-update-utmp* \
 && systemctl mask systemd-modules-load.service \
 && systemctl enable dbus.socket dbus-broker sshd

# The repository: the distribution's packages the tests install, each with what it needs beyond the
# base, and the small packages `make-repo.sh` builds.
FROM base AS repo
COPY make-repo.sh /root/
RUN sh /root/make-repo.sh /srv/fettle

FROM base
COPY --from=repo /srv/fettle /srv/fettle
RUN sed -i 's/^enabled *= *1/enabled=0/' /etc/yum.repos.d/*.repo \
 && printf '[fettle-base]\nname=fettle base\nbaseurl=file:///srv/fettle/base\nenabled=1\ngpgcheck=0\n' \
      > /etc/yum.repos.d/fettle-base.repo \
 && dnf clean all \
 && dnf makecache

# The RHEL family's /etc/shadow has mode 0000, which root reads by a capability. The Ubuntu kernel the
# containers run on confines every `unix_chkpwd` by its path and takes that capability away, so PAM
# would refuse each login; with mode 0400 root reads it as its owner.
ARG PUBKEY
RUN useradd -m -s /bin/bash fettle \
 && useradd -m -s /bin/bash fettlepw \
 && echo 'fettlepw:fettlepw' | chpasswd \
 && chmod 0400 /etc/shadow \
 && echo 'fettle ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/fettle \
 && echo 'fettlepw ALL=(ALL) ALL' > /etc/sudoers.d/fettlepw \
 && chmod 0440 /etc/sudoers.d/fettle /etc/sudoers.d/fettlepw \
 && for u in fettle fettlepw; do \
      install -d -m 700 -o $u -g $u /home/$u/.ssh \
      && echo "$PUBKEY" > /home/$u/.ssh/authorized_keys \
      && chown $u:$u /home/$u/.ssh/authorized_keys \
      && chmod 600 /home/$u/.ssh/authorized_keys; \
    done \
 && printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\nPermitRootLogin no\n' \
      > /etc/ssh/sshd_config.d/10-fettle.conf

STOPSIGNAL SIGRTMIN+3
EXPOSE 22
CMD ["/sbin/init"]
