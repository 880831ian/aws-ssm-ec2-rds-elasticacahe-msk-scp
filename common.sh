#! /bin/bash

# 顏色設定
RED="\033[1;31m"
GREEN="\033[1;32m"
YELLOW="\033[1;33m"
BLUE="\033[1;34m"
WHITE="\033[0m"

# 檢查必要命令是否安裝，如果沒有安裝則提示用戶安裝
check_command() {
    if ! command -v ${1} 1>/dev/null; then
        read -r -e -p "本腳本需要安裝 ${1}，請確認是否安裝並繼續執行？(Y/N)：" continue
        case $continue in
        Y | y)
            brew install ${1}
            ;;
        N | n)
            echo "未安裝 ${1}，退出腳本。"
            exit
            ;;
        *)
            echo -e "\n無效參數 ($REPLY)，請重新輸入\n"
            exit
            ;;
        esac
    fi
}

ec2_ssh() {
    # 選擇 SSH 公鑰
    ssh_pub_key=$(ls ~/.ssh/*.pub | fzf --header="選擇 SSH 公鑰" --reverse)

    if [ -z "$ssh_pub_key" ]; then
        echo -e "${RED}未選擇公鑰，退出${WHITE}"
        exit 1
    fi

    # 取得對應的私鑰
    ssh_priv_key="${ssh_pub_key%.pub}"

    if [ ! -f "$ssh_priv_key" ]; then
        echo -e "${RED}找不到對應的私鑰，退出${WHITE}"
        exit 1
    fi

    echo -e "${BLUE}正在發送 SSH 公鑰到 EC2： ${instance_name} (${instance_id}) ...${WHITE}"

    SSM_CONFIG="\n
# SSH over Session Manager
Host i-* mi-*
  ProxyCommand sh -c \"aws ssm start-session --target %h --document-name AWS-StartSSHSession --parameters 'portNumber=%p'\"
    "

    # 檢查 ~/.ssh/config 是否已經包含該設定
    if ! grep -q "Host i-\* mi-\*" ~/.ssh/config 2>/dev/null; then
        echo "➕ 新增 SSM 設定到 ~/.ssh/config ..."
        # 確保 ~/.ssh 目錄存在
        mkdir -p "$HOME/.ssh"

        # 將設定追加到 ~/.ssh/config
        echo -e "$SSM_CONFIG" >> ~/.ssh/config
    fi

    # 透過 AWS EC2 Instance Connect 發送公鑰
    response=$(aws ec2-instance-connect send-ssh-public-key \
        --region "$region" \
        --availability-zone "${zone}" \
        --instance-id "${instance_id}" \
        --instance-os-user root \
        --ssh-public-key "file://${ssh_pub_key}" \
        --no-cli-pager)

    # 檢查 Success 是否為 true
    success=$(echo "$response" | jq -r '.Success')

    if [ "$success" != "true" ]; then
        echo -e "${RED}發生錯誤，請檢查 SSH 公鑰傳送過程${WHITE}"
    fi
}