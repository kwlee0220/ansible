#!/bin/bash
# =============================================================================
# 이 컴퓨터(Ubuntu 22.04)에 사용자 계정을 만든다.
#   - sudo 그룹에 넣고, sudo 실행 시 비밀번호를 묻지 않게 한다.
#   - 계정의 SSH key(~/.ssh/id_rsa)를 passphrase 없이 생성한다.
#   - (--samba 지정 시) 계정의 홈 디렉토리를 samba 로 공유한다.
#
# 사용법:
#   ./create_user.sh --user <id> --passwd <passwd> [--samba [<share_id>]]
#
# --samba 의 <share_id> 를 생략하면 계정 이름을 공유 이름으로 쓴다. samba 접속
# 계정과 비밀번호는 --user, --passwd 와 같다.
#
# root 또는 sudo 가능한 계정으로 실행한다. 일반 계정이면 'sudo ./create_user.sh'
# 로 실행하지 말 것: sudo 가 비밀번호가 포함된 명령행을 로그에 남긴다.
# 필요한 부분에서만 스크립트가 직접 sudo 를 호출한다.
#
# 실제 작업은 다음 playbook 과 role 을 차례로 실행해서 수행한다.
#   - playbooks/linux/add_user.yml                       계정 생성
#   - allow_sudo, generate_ssh_key role                  sudo 설정, SSH key 생성
#   - playbooks/linux/samba/add_samba_client_share.yml   samba 공유 (--samba)
# =============================================================================
set -euo pipefail

usage() {
    echo "사용법: $(basename "$0") --user <id> --passwd <passwd> [--samba [<share_id>]]"
}

die() {
    echo "오류: $*" >&2
    exit 1
}

user_id=""
passwd=""
samba=false
share_id=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --user|--passwd)
            [[ $# -ge 2 ]] || die "$1 의 값이 없습니다."
            if [[ "$1" == "--user" ]]; then user_id="$2"; else passwd="$2"; fi
            shift 2
            ;;
        --samba)
            samba=true
            shift
            # 다음 인자가 옵션이 아니면 공유 이름으로 본다.
            if [[ $# -gt 0 && "$1" != -* ]]; then
                share_id="$1"
                shift
            fi
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage >&2
            die "알 수 없는 인자입니다: $1"
            ;;
    esac
done

if [[ -z "$user_id" || -z "$passwd" ]]; then
    usage >&2
    die "--user 와 --passwd 를 모두 지정하세요."
fi

# '.' 이 들어간 이름은 허용하지 않는다: sudo 가 /etc/sudoers.d 에서 이름에 '.' 이
# 있는 파일을 무시하므로 NOPASSWD 설정이 적용되지 않는다.
[[ "$user_id" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] \
    || die "계정 이름은 영문 소문자, 숫자, '_', '-' 로 32자까지 쓸 수 있습니다: $user_id"

# 기존 계정의 비밀번호를 덮어쓰지 않도록 멈춘다.
if getent passwd "$user_id" > /dev/null; then
    die "이미 존재하는 계정입니다: $user_id"
fi

if $samba; then
    share_id="${share_id:-$user_id}"
    [[ "$share_id" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] \
        || die "공유 이름은 영문자, 숫자, '_', '-', '.' 만 쓸 수 있습니다: $share_id"
    # smb.conf 에서 특별한 의미를 갖는 section 이름
    case "${share_id,,}" in
        global|homes|printers) die "공유 이름으로 쓸 수 없습니다: $share_id" ;;
    esac
    # 다른 계정의 기존 공유를 덮어쓰지 않도록 멈춘다. (이름은 대소문자 구분 없음)
    if [[ -f /etc/samba/smb.conf ]] \
        && grep -qiE "^[[:space:]]*\[[[:space:]]*${share_id//./\\.}[[:space:]]*\]" /etc/samba/smb.conf; then
        die "이미 존재하는 samba 공유입니다: $share_id"
    fi
fi

command -v ansible-playbook > /dev/null \
    || die "ansible 이 없습니다. 먼저 'bash setup_ansible.sh' 로 설치하세요."
command -v sudo > /dev/null \
    || die "sudo 가 없습니다. 먼저 'apt install sudo' 로 설치하세요."

cd "$(dirname "$(readlink -f "$0")")"

as_root=()
[[ $EUID -eq 0 ]] || as_root=(sudo)

# 비밀번호가 ansible 프로세스의 명령행과 sudo 로그에 남지 않도록 임시 디렉토리(0700)의
# 파일로 넘긴다. !unsafe 는 비밀번호에 '{{' 가 있어도 템플릿으로 해석하지 않게 한다.
work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT
vars_file="$work_dir/vars.yml"
printf '%s\0%s' "$user_id" "$passwd" | python3 -c '
import json, sys
user_id, password = sys.stdin.buffer.read().decode("utf-8").split("\0")
text = "user_id: {}\npassword: !unsafe {}\n".format(
    json.dumps(user_id), json.dumps(password, ensure_ascii=False))
sys.stdout.buffer.write(text.encode("utf-8"))
' > "$vars_file"

# 새 계정에 적용할 role 들을 실행하는 play
cat > "$work_dir/setup_account.yml" <<'PLAY'
- name: Allow passwordless sudo and generate an SSH key
  hosts: all
  become: true

  roles:
    - role: allow_sudo

    - role: generate_ssh_key
      become_user: "{{ user_id }}"
      vars:
        user_home_dir: "/home/{{ user_id }}"
PLAY

playbooks=(playbooks/linux/add_user.yml "$work_dir/setup_account.yml")
if $samba; then
    playbooks+=(playbooks/linux/samba/add_samba_client_share.yml)
    # 이 playbook 의 기본값은 접속 계정(여기서는 root) 기준이므로 모두 지정한다.
    cat >> "$vars_file" <<VARS
samba_client: "$user_id"
samba_password: "{{ password }}"
share_name: "$share_id"
share_path: "/home/$user_id"
VARS
fi

# 전체를 root 로 실행한다. ansible.cfg 의 roles_path(~/ansible/roles)는 root 의
# 홈에서는 맞지 않으므로 이 저장소의 roles 를 직접 지정한다.
"${as_root[@]}" env ANSIBLE_ROLES_PATH="$PWD/roles" \
    ansible-playbook -i localhost, -c local \
    "${playbooks[@]}" -e "@$vars_file"

echo
echo "계정을 생성했습니다: $user_id"
echo "SSH 공개키: /home/$user_id/.ssh/id_rsa.pub"
if $samba; then
    echo "Samba 공유: \\\\$(hostname)\\$share_id (/home/$user_id)"
fi
