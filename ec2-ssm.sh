#! /bin/bash
source ./common.sh

operation_array=("連線到該 EC2 內" "透過 EC2 連線到 RDS or ElastiCache or MSK" "本機複製檔案/資料夾到 EC2" "EC2 複製檔案/資料夾到本機")

# 檢查列表中的命令
commands_to_check=("aws" "fzf")
for cmd in "${commands_to_check[@]}"; do
    check_command "$cmd"
done

# 獲取當前區域
region=$(aws configure get region)
if [ -z "$region" ]; then
    echo -e "${RED}未配置區域，請使用 'aws configure' 命令配置區域。${WHITE}"
    exit 1
fi

# 檢查 session-manager-plugin 是否存在，不存在則安裝
if [ ! -f "/usr/local/sessionmanagerplugin/bin/session-manager-plugin" ]; then
    echo -e "${YELLOW}session-manager-plugin 未安裝。正在安裝...${WHITE}"

    # 判斷是否為 ARM 架構
    if [ "$(uname -m)" = "arm64" ]; then
        echo "Detected Apple Silicon (ARM64)"
        URL="https://s3.amazonaws.com/session-manager-downloads/plugin/latest/mac_arm64/sessionmanager-bundle.zip"
    else
        echo "Detected Intel (x86_64)"
        URL="https://s3.amazonaws.com/session-manager-downloads/plugin/latest/mac/sessionmanager-bundle.zip"
    fi

    curl "$URL" -o "sessionmanager-bundle.zip"
    unzip sessionmanager-bundle.zip
    sudo ./sessionmanager-bundle/install -i /usr/local/sessionmanagerplugin -b /usr/local/bin/session-manager-plugin

    rm -rf sessionmanager-bundle.zip sessionmanager-bundle
fi

echo -e "${BLUE}正在取得已開機的 EC2 機器資訊 ...${WHITE}"

instances=$(aws ec2 describe-instances --region "$region" \
  --filters "Name=instance-state-name,Values=running" \
  --query "Reservations[*].Instances[*].[Tags[?Key=='Name'].Value | [0], InstanceId, InstanceType, PrivateIpAddress, Placement.AvailabilityZone]" \
  --output text)

# 將結果存到陣列
IFS=$'\n' read -rd '' -a instance_array <<<"$instances"

instance=$(printf '%s\n' "${instance_array[@]}" | fzf --prompt="👆 請選擇要用 Session Manager 登入的 EC2 資訊：(${region})")

instance_name=$(echo $instance | awk '{print $1}')
instance_id=$(echo $instance | awk '{print $2}')
instance_type=$(echo $instance | awk '{print $3}')
instance_ip=$(echo $instance | awk '{print $4}')
zone=$(echo $instance | awk '{print $5}')

if [ -z "$instance_id" ]; then
    echo -e "${RED}未選擇 EC2 實例，退出。${WHITE}"
    exit 1
fi

echo -e "${GREEN}選擇的 EC2 實例： ${instance_name} (${instance_id}) ...${WHITE}"
operation=$(printf '%s\n' "${operation_array[@]}" | fzf --prompt="👆 選擇操作：(${region})")

case "$operation" in
  "連線到該 EC2 內")
    echo -e "${GREEN}正在透過 Session Manager 登入 EC2： ${instance_name} (${instance_id}) ...${WHITE}"

    aws ssm start-session --target "${instance_id}" --document-name "AWS-StartInteractiveCommand" --parameters '{"command":["sudo -i;cd /"]}'
    ;;
  "透過 EC2 連線到 RDS or ElastiCache or MSK")
    # 選擇服務
    service_type=$(echo -e "RDS\nElasticache\nMSK" | fzf --header="選擇服務")

    case "$service_type" in
      "RDS")
        read -p "輸入主機（Host）： " host
        read -p "輸入本地 Port（預設 3306，預設則按 Enter）： " local_port
        local_port=${local_port:-3306}
        service_port=3306
        echo -e "${GREEN}正在設置 port forwarding 到 RDS 主機： ${host} Port： ${local_port} ...${WHITE}"

        aws ssm start-session \
          --target "${instance_id}" \
          --document-name "AWS-StartPortForwardingSessionToRemoteHost" \
          --parameters "{\"host\":[\"${host}\"], \"portNumber\":[\"${service_port}\"], \"localPortNumber\":[\"${local_port}\"]}"
        ;;

      "Elasticache")
        read -p "輸入主機（Host）： " host
        read -p "輸入本地 Port（預設 6379，預設則按 Enter）： " local_port
        local_port=${local_port:-6379}
        service_port=6379
        echo -e "${GREEN}正在設置 port forwarding 到 Elasticache 主機： ${host} Port： ${local_port} ...${WHITE}"

        aws ssm start-session \
          --target "${instance_id}" \
          --document-name "AWS-StartPortForwardingSessionToRemoteHost" \
          --parameters "{\"host\":[\"${host}\"], \"portNumber\":[\"${service_port}\"], \"localPortNumber\":[\"${local_port}\"]}"
        ;;

      "MSK")
        # 檢查 kafka-proxy 是否存在，不存在則詢問是否安裝
        if ! command -v kafka-proxy &> /dev/null; then
            echo -e "${YELLOW}由於 MSK 連線與其他不同，需要額外安裝 kafka-proxy 來代理連線到 MSK 上，詳細可以參考： https://github.com/grepplabs/kafka-proxy${WHITE}"
            read -p "是否要安裝 kafka-proxy？(y/N): " install_kafka_proxy

            if [[ "$install_kafka_proxy" =~ ^[Yy]$ ]]; then
                echo -e "${YELLOW}正在安裝 kafka-proxy...${WHITE}"

                # 判斷是否為 ARM 架構
                if [ "$(uname -m)" = "arm64" ]; then
                    ARCH="arm64"
                else
                    ARCH="amd64"
                fi

                curl -Ls "https://github.com/grepplabs/kafka-proxy/releases/download/v0.4.3/kafka-proxy-v0.4.3-darwin-${ARCH}.tar.gz" | tar xz
                sudo mv ./kafka-proxy /usr/local/bin/kafka-proxy

                echo -e "${GREEN}kafka-proxy 安裝完成！${WHITE}"
            else
                echo -e "${RED}取消安裝，退出腳本。${WHITE}"
                exit 1
            fi
        fi

        read -p "輸入 MSK Brokers（用逗號分隔，例如 b-1.xxx:9092,b-2.xxx:9092）： " brokers_input
        base_port=9092
        proxy_base_port=30001

        IFS=',' read -ra broker_arr <<< "$brokers_input"
        bootstrap_servers=""
        index=0
        session_pids=()
        proxy_pid=""
        bootstrap_mappings=()
        dial_mappings=()
        local_connections=()
        cleanup_done=false

        # 建立陷阱處理函數，當腳本退出時清理資源
        cleanup_kafka() {
            # 防止重複執行清理
            if [ "$cleanup_done" = true ]; then
                return
            fi
            cleanup_done=true

            echo -e "${YELLOW}正在清理 MSK 連線...${WHITE}"

            # 終止 kafka-proxy
            if [ -n "$proxy_pid" ] && kill -0 "$proxy_pid" 2>/dev/null; then
                echo -e "${RED}終止 kafka-proxy PID: $proxy_pid${WHITE}"
                kill "$proxy_pid" 2>/dev/null
            fi

            # 終止所有 SSM session
            for pid in "${session_pids[@]}"; do
                if kill -0 "$pid" 2>/dev/null; then
                    echo -e "${RED}終止 session PID: $pid${WHITE}"
                    kill "$pid" 2>/dev/null
                fi
            done
        }

        # 設置陷阱，當收到 SIGINT (Ctrl+C) 或腳本退出時執行清理
        trap cleanup_kafka EXIT INT TERM

        echo -e "${GREEN}正在設置 MSK 多 broker 的 port forwarding...${WHITE}"
        for broker_with_port in "${broker_arr[@]}"; do
          broker_host=$(echo "$broker_with_port" | cut -d':' -f1)
          remote_port=$(echo "$broker_with_port" | cut -d':' -f2)
          local_port=$((base_port + index))
          proxy_port=$((proxy_base_port + index))

          echo -e "${GREEN}➡️  轉發 $broker_host:$remote_port ➜ 127.0.0.1:$local_port${WHITE}"

          # 啟動 SSM session 並記錄 PID
          aws ssm start-session \
            --target "${instance_id}" \
            --document-name "AWS-StartPortForwardingSessionToRemoteHost" \
            --parameters "{\"host\":[\"${broker_host}\"], \"portNumber\":[\"${remote_port}\"], \"localPortNumber\":[\"${local_port}\"]}" &

          session_pids+=($!)

          # 準備 kafka-proxy 的 mapping 參數
          bootstrap_mappings+=("--bootstrap-server-mapping" "${broker_host}:${remote_port},0.0.0.0:${proxy_port}")
          dial_mappings+=("--dial-address-mapping" "${broker_host}:${remote_port},localhost:${local_port}")
          local_connections+=("localhost:${proxy_port}")

          bootstrap_servers+="$broker_host:$remote_port,"
          ((index++))
        done

        # 等待 SSM session 建立
        echo -e "${YELLOW}等待 SSM session 建立...${WHITE}"
        sleep 5

        # 啟動 kafka-proxy
        echo -e "${GREEN}正在啟動 kafka-proxy...${WHITE}"
        kafka-proxy server \
          "${bootstrap_mappings[@]}" \
          "${dial_mappings[@]}" &

        proxy_pid=$!

        # 等待 kafka-proxy 啟動
        sleep 3

        # 顯示連線資訊
        bootstrap_servers=${bootstrap_servers%,} # 移除最後逗號
        echo -e "${YELLOW}原始 MSK bootstrap.servers：${WHITE}"
        echo "$bootstrap_servers"
        echo
        echo -e "${GREEN}✅ 本機可用的 MSK 連線地址：${WHITE}"
        for conn in "${local_connections[@]}"; do
            echo -e "${GREEN}  📍 $conn${WHITE}"
        done
        echo
        echo -e "${YELLOW}您可以在本機使用以上任一地址連接到 MSK cluster${WHITE}"

        echo -e "${GREEN}所有 MSK broker 連線已建立${WHITE}"
        echo -e "${YELLOW}按 Ctrl+C 或關閉終端來中斷所有連線並清理設定${WHITE}"

        # 等待用戶中斷
        wait
        ;;
    esac
    ;;
  "本機複製檔案/資料夾到 EC2")
    ec2_ssh
    read -p "輸入本機檔案/資料夾絕對路徑： " local_path
    read -p "輸入遠端檔案/資料夾絕對路徑： " remote_path
    scp -o "IdentitiesOnly=yes" -i ${ssh_priv_key} -r ${local_path} root@${instance_id}:${remote_path}
    ;;

  "EC2 複製檔案/資料夾到本機")
    ec2_ssh
    read -p "輸入遠端檔案/資料夾絕對路徑： " remote_path
    read -p "輸入本機檔案/資料夾絕對路徑： " local_path
    scp -o "IdentitiesOnly=yes" -i ${ssh_priv_key} -r root@${instance_id}:${remote_path} ${local_path}
    ;;
  *)
    echo "無效選擇，退出"
    exit 1
    ;;
esac