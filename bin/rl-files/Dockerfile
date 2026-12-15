FROM rockylinux:10

RUN dnf update -y && \
    dnf -y --allowerasing install \
        procps-ng tmux git curl wget rsync vim diffutils iproute iputils nmap-ncat && \
    dnf install -y openssh-clients && \
    dnf install -y openssh-server && \
    dnf install -y ansible-core && \
    ssh-keygen -A && \
    dnf install -y epel-release && \
    dnf install -y zip unzip && \
    dnf install -y make perl python3-pip && \
    dnf install -y tesseract poppler-utils pdftk ghostscript && \
    python3 -m venv /opt/py3 && \
    /opt/py3/bin/pip install --upgrade pip && \
    /opt/py3/bin/pip install img2pdf && \
    chmod -R a+rX /opt/py3 && \
    ln -s /opt/py3/bin/img2pdf /usr/local/bin/img2pdf && \
    useradd -s /bin/bash -m om && \
    (echo "om:welcome" | chpasswd) && \
    dnf -y install sudo && \
    (echo 'om ALL=(ALL) NOPASSWD: ALL' >/etc/sudoers.d/om) && \
    echo

#EXPOSE 22

CMD ["/usr/sbin/sshd", "-D"]
