#!/bin/bash
WORKDIR=$(dirname $(readlink -f $0))
cd $WORKDIR
pid_file=$WORKDIR/pid/pid_mtproxy

check_sys() {
    local checkType=$1
    local value=$2

    local release=''
    local systemPackage=''

    if [[ -f /etc/redhat-release ]]; then
        release="centos"
        systemPackage="yum"
    elif grep -Eqi "debian|raspbian" /etc/issue; then
        release="debian"
        systemPackage="apt"
    elif grep -Eqi "ubuntu" /etc/issue; then
        release="ubuntu"
        systemPackage="apt"
    elif grep -Eqi "centos|red hat|redhat" /etc/issue; then
        release="centos"
        systemPackage="yum"
    elif grep -Eqi "debian|raspbian" /proc/version; then
        release="debian"
        systemPackage="apt"
    elif grep -Eqi "ubuntu" /proc/version; then
        release="ubuntu"
        systemPackage="apt"
    elif grep -Eqi "centos|red hat|redhat" /proc/version; then
        release="centos"
        systemPackage="yum"
    fi

    if [[ "${checkType}" == "sysRelease" ]]; then
        if [ "${value}" == "${release}" ]; then
            return 0
        else
            return 1
        fi
    elif [[ "${checkType}" == "packageManager" ]]; then
        if [ "${value}" == "${systemPackage}" ]; then
            return 0
        else
            return 1
        fi
    fi
}

function get_ip_public() {
    public_ip=$(curl -s https://api.ip.sb/ip -A Mozilla --ipv4)
    [ -z "$public_ip" ] && public_ip=$(curl -s ipinfo.io/ip -A Mozilla --ipv4)
    echo $public_ip
}

function get_ip_private() {
    echo $(ip a | grep inet | grep -v 127.0.0.1 | grep -v inet6 | awk '{print $2}' | cut -d "/" -f1 | awk 'NR==1 {print $1}')
}

function get_nat_ip_param() {
    nat_ip=$(get_ip_private)
    public_ip=$(get_ip_public)
    nat_info=""
    if [[ $nat_ip != $public_ip ]]; then
        nat_info="--nat-info ${nat_ip}:${public_ip}"
    fi
    echo $nat_info
}

function get_cpu_core() {
    echo $(cat /proc/cpuinfo | grep "processor" | wc -l)
}

function get_architecture(){
    local architecture=""
    case $(uname -m) in
        i386)   architecture="386" ;;
        i686)   architecture="386" ;;
        x86_64) architecture="amd64" ;;
        arm|aarch64|aarch)    dpkg --print-architecture | grep -q "arm64" && architecture="arm64" || architecture="armv6l" ;;
        *)  echo "Unsupported system architecture "$(uname -m) && exit 1 ;;
    esac
    echo $architecture
}

function check_ps_not_install_to_install(){
    if type ps >/dev/null 2>&1; then
        return 1
    else 
        if check_sys packageManager yum; then
            yum install -y procps-ng.x86_64
        elif check_sys packageManager apt; then
            apt-get -y update
            apt install -y procps
        fi
        return 0
    fi
}

function pid_exists() {
    check_ps_not_install_to_install
    local exists=$(ps aux | awk '{print $2}' | grep -w $1)
    if [[ ! $exists ]]; then
        return 0
    else
        return 1
    fi
}


function build_mtproto() {
    cd $WORKDIR
    local platform=$(uname -m)

    if [[ "$platform" == "x86_64" ]];then
        if [ ! -d 'MTProxy' ]; then
            git clone https://github.com/TelegramMessenger/MTProxy --depth=1
        fi
        cd MTProxy
        sed -i 's/CFLAGS\s*=[^\r]\+/& -fcommon\r/' Makefile
        make && cd objs/bin
        cp -f $WORKDIR/MTProxy/objs/bin/mtproto-proxy $WORKDIR
        cd $WORKDIR
    else
        if [[ -f "WORKDIR/mtg" ]];then
            return
        fi

        # golang 
        local arch=$(get_architecture)
        rm -f golang.tar.gz
        #  https://go.dev/dl/go1.18.4.linux-amd64.tar.gz
        local golang_url="https://go.dev/dl/go1.18.4.linux-$arch.tar.gz"
        wget $golang_url -O golang.tar.gz
        rm -rf $WORKDIR/go && tar -C $WORKDIR -xzf golang.tar.gz
        export PATH=$PATH:$WORKDIR/go/bin

        go version
        if [[ $? != 0 ]];then
            local uname_m=$(uname -m)
            local architecture_origin=$(dpkg --print-architecture)
            echo -e "[\033[33mError\033[0m] golang download failed, please check!!! arch: $arch, platform: $platform,  uname: $uname_m, architecture_origin: $architecture_origin download url: $golang_url"
            exit 1
        fi

        rm -rf build-mtg
        git clone https://github.com/9seconds/mtg.git -b v1 build-mtg --depth=1
        cd build-mtg && make static
        
        if [[ ! -f "$WORKDIR/build-mtg/mtg" ]];then
            echo -e "[\033[33mError\033[0m] Build fail for mtg, please check!!! $arch"
            exit 1
        fi

        cp -f $WORKDIR/build-mtg/mtg $WORKDIR && chmod +x $WORKDIR/mtg

        # clean
        rm -rf $WORKDIR/build-mtg  $WORKDIR/golang.tar.gz  $WORKDIR/go
    fi
}

function get_mtg_provider(){
    local arch=$(uname -m)
    if [[ "$arch" == "x86_64" ]];then
        echo "mtproto-proxy"
    else
        echo "mtg"
    fi
}

install() {
    cd $WORKDIR
    if [ ! -d "./pid" ]; then
        mkdir "./pid"
    fi

    xxd_status=1
    echo a | xxd -ps &>/dev/null
    if [ $? != "0" ]; then
        xxd_status=0
    fi

    if check_sys packageManager yum; then
        yum install -y openssl-devel zlib-devel iproute wget git curl
        yum groupinstall -y "Development Tools"
        if [ $xxd_status == 0 ]; then
            yum install -y vim-common
        fi
    elif check_sys packageManager apt; then
        apt-get -y update
        apt install -y git curl build-essential libssl-dev zlib1g-dev iproute2 wget
        if [ $xxd_status == 0 ]; then
            apt install -y xxd || apt install -y vim-common
        fi
    fi

    build_mtproto
}

print_line() {
    echo -e "========================================="
}

validate_secret_format() {
    local s="$1"
    if [[ -z "$s" ]] || ! echo "$s" | grep -Eq '^[A-Fa-f0-9]{32}$'; then
        echo -e "[\033[33m错误\033[0m] SECRET格式必须为32位十六进制"
        exit 1
    fi
}

is_valid_port() {
    [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

check_port_listening() {
    local p="$1"
    ss -lnt 2>/dev/null | grep -q ":$p " && return 0
    netstat -lnt 2>/dev/null | grep -q ":$p " && return 0
    return 1
}

check_outbound() {
    curl -m 5 -s https://api.telegram.org >/dev/null 2>&1 && return 0
    curl -m 5 -s https://core.telegram.org >/dev/null 2>&1 && return 0
    return 1
}

config_mtp() {
    cd $WORKDIR
    echo -e "检测到您的配置文件不存在, 为您指引生成!" && print_line
    while true; do
        default_port=443
        echo -e "请输入一个客户端连接端口 [1-65535]"
        read -p "(默认端口: ${default_port}):" input_port
        input_port=$(echo "$input_port" | tr -d '[:space:]')
        [ -z "${input_port}" ] && input_port=${default_port}
        if is_valid_port "$input_port"; then
            echo
            echo "---------------------------"
            echo "port = ${input_port}"
            echo "---------------------------"
            echo
            break
        fi
        echo -e "[\033[33m错误\033[0m] 请重新输入一个客户端连接端口 [1-65535]"
    done

    # 管理端口
    while true; do
        default_manage=8888
        echo -e "请输入一个管理端口 [1-65535]"
        read -p "(默认端口: ${default_manage}):" input_manage_port
        input_manage_port=$(echo "$input_manage_port" | tr -d '[:space:]')
        [ -z "${input_manage_port}" ] && input_manage_port=${default_manage}
        if is_valid_port "$input_manage_port" && [ "$input_manage_port" != "$input_port" ]; then
            echo
            echo "---------------------------"
            echo "manage port = ${input_manage_port}"
            echo "---------------------------"
            echo
            break
        fi
        echo -e "[\033[33m错误\033[0m] 请重新输入一个管理端口 [1-65535]"
    done

    # domain (留空可禁用FakeTLS)
    while true; do
        echo -e "请输入一个需要伪装的域名（留空禁用FakeTLS）："
        read -p "(默认留空):" input_domain
        input_domain=$(echo "$input_domain" | tr -d '[:space:]')
        if [ -z "${input_domain}" ]; then
            echo
            echo "---------------------------"
            echo "伪装域名 = <未设置，禁用FakeTLS>"
            echo "---------------------------"
            echo
            break
        fi
        [[ "$input_domain" == http://* ]] && input_domain="${input_domain#http://}"
        [[ "$input_domain" == https://* ]] && input_domain="${input_domain#https://}"
        http_code=$(curl -I -m 10 -o /dev/null -s -w '%{http_code}' "https://$input_domain" 2>/dev/null)
        if [[ "$http_code" =~ ^(200|301|302)$ ]]; then
            echo
            echo "---------------------------"
            echo "伪装域名 = ${input_domain}"
            echo "---------------------------"
            echo
            break
        fi
        echo -e "[\033[33m状态码：${http_code}错误\033[0m] 域名无法访问,请重新输入或更换域名!"
    done

    # config info
    public_ip=$(get_ip_public)
    secret=$(openssl rand -hex 16 2>/dev/null)
    if [[ -z "$secret" ]]; then
        secret=$(head -c 16 /dev/urandom | xxd -ps)
    fi
    validate_secret_format "$secret"

    # proxy tag
    while true; do
        default_tag=""
        echo -e "请输入你需要推广的TAG："
        echo -e "若没有,请联系 @MTProxybot 进一步创建你的TAG, 可能需要信息如下："
        echo -e "IP: ${public_ip}"
        echo -e "PORT: ${input_port}"
        echo -e "SECRET(可以随便填): ${secret}"
        read -p "(留空则跳过):" input_tag
        input_tag=$(echo "$input_tag" | tr -d '[:space:]')
        [ -z "${input_tag}" ] && input_tag=${default_tag}
        if [ -z "$input_tag" ] || [[ "$input_tag" =~ ^[A-Za-z0-9]{32}$ ]]; then
            echo
            echo "---------------------------"
            echo "PROXY TAG = ${input_tag}"
            echo "---------------------------"
            echo
            break
        fi
        echo -e "[\033[33m错误\033[0m] TAG格式不正确!"
    done

    curl -s https://core.telegram.org/getProxySecret -o proxy-secret
    curl -s https://core.telegram.org/getProxyConfig -o proxy-multi.conf
    cat >./mtp_config <<EOF
#!/bin/bash
secret="${secret}"
port=${input_port}
web_port=${input_manage_port}
domain="${input_domain}"
proxy_tag="${input_tag}"
EOF
    echo -e "配置已经生成完毕!"
}

is_systemd_managed() {
    command -v systemctl >/dev/null 2>&1 && [ -f "$SERVICE_FILE" ]
}

status_mtp() {
    if is_systemd_managed; then
        systemctl is-active --quiet ${SERVICE_NAME}.service && return 1
        return 0
    fi
    if [ -f $pid_file ]; then
        pid_exists $(cat $pid_file)
        if [[ $? == 1 ]]; then
            return 1
        fi
    fi
    return 0
}

info_mtp() {
    status_mtp
    if [ $? == 1 ]; then
        source ./mtp_config
        public_ip=$(get_ip_public)
        client_secret="${secret}"
        if [ -n "$domain" ]; then
            domain_hex=$(xxd -pu <<<$domain | sed 's/0a//g')
            client_secret="ee${secret}${domain_hex}"
        fi
        echo -e "TMProxy代理: \033[32m运行中\033[0m"
        echo -e "服务器IP：\033[31m$public_ip\033[0m"
        echo -e "服务器端口：\033[31m$port\033[0m"
        echo -e "MTProxy Secret:  \033[31m$client_secret\033[0m"
        echo -e "TG一键链接: https://t.me/proxy?server=${public_ip}&port=${port}&secret=${client_secret}"
        echo -e "TG一键链接: tg://proxy?server=${public_ip}&port=${port}&secret=${client_secret}"
    else
        echo -e "TMProxy+TLS代理: \033[33m已停止\033[0m"
    fi
}

run_mtp() {
    cd $WORKDIR
    if is_systemd_managed; then
        systemctl start ${SERVICE_NAME}.service
        sleep 2
        info_mtp
        return
    fi
    status_mtp
    if [ $? == 1 ]; then
        echo -e "提醒：\033[33mMTProxy已经运行，请勿重复运行!\033[0m"
    else
        mtg_provider=$(get_mtg_provider)
        source ./mtp_config
        validate_secret_format "$secret"
        if [[ "$mtg_provider" == "mtg" ]];then
            client_secret="${secret}"
            if [ -n "$domain" ]; then
                domain_hex=$(xxd -pu <<<$domain | sed 's/0a//g')
                client_secret="ee${secret}${domain_hex}"
            fi
            ./mtg run $client_secret $proxy_tag -b 0.0.0.0:$port --multiplex-per-connection 500 >/dev/null 2>&1 &
        else
            curl -s https://core.telegram.org/getProxyConfig -o proxy-multi.conf
            nat_info=$(get_nat_ip_param)
            workerman=$(get_cpu_core)
            tag_arg=""
            [[ -n "$proxy_tag" ]] && tag_arg="-P $proxy_tag"
            domain_arg=""
            [[ -n "$domain" ]] && domain_arg="--domain $domain"
            ./mtproto-proxy -u nobody -p $web_port -H $port -S $secret --aes-pwd proxy-secret proxy-multi.conf -M $workerman $tag_arg $domain_arg $nat_info >/dev/null 2>&1 &    
        fi

        echo $! >$pid_file
        sleep 2
        check_port_listening "$port"
        if [ $? != 0 ]; then
            echo -e "[\033[33m警告\033[0m] 端口未监听，可能启动失败或被防火墙阻止"
        fi
        check_outbound
        if [ $? != 0 ]; then
            echo -e "[\033[33m警告\033[0m] 无法访问 Telegram 网络，可能被上游阻断"
        fi
        info_mtp
    fi
}

run_mtp_foreground() {
    cd $WORKDIR
    source ./mtp_config
    validate_secret_format "$secret"
    mtg_provider=$(get_mtg_provider)
    if [[ "$mtg_provider" == "mtg" ]];then
        client_secret="${secret}"
        if [ -n "$domain" ]; then
            domain_hex=$(xxd -pu <<<$domain | sed 's/0a//g')
            client_secret="ee${secret}${domain_hex}"
        fi
        exec ./mtg run $client_secret $proxy_tag -b 0.0.0.0:$port --multiplex-per-connection 500
    else
        curl -s https://core.telegram.org/getProxyConfig -o proxy-multi.conf
        nat_info=$(get_nat_ip_param)
        workerman=$(get_cpu_core)
        tag_arg=""
        [[ -n "$proxy_tag" ]] && tag_arg="-P $proxy_tag"
        domain_arg=""
        [[ -n "$domain" ]] && domain_arg="--domain $domain"
        exec ./mtproto-proxy -u nobody -p $web_port -H $port -S $secret --aes-pwd proxy-secret proxy-multi.conf -M $workerman $tag_arg $domain_arg $nat_info
    fi
}

debug_mtp() {
    cd $WORKDIR
    source ./mtp_config
    mtg_provider=$(get_mtg_provider)
    nat_info=$(get_nat_ip_param)
    workerman=$(get_cpu_core)
    tag_arg=""
    [[ -n "$proxy_tag" ]] && tag_arg="-P $proxy_tag"
    echo "当前正在运行调试模式："
    echo -e "\t你随时可以通过 Ctrl+C 进行取消操作"
    if [[ "$mtg_provider" == "mtg" ]];then
        client_secret="${secret}"
        if [ -n "$domain" ]; then
            domain_hex=$(xxd -pu <<<$domain | sed 's/0a//g')
            client_secret="ee${secret}${domain_hex}"
        fi
        echo " ./mtg run $client_secret $proxy_tag -b 0.0.0.0:$port --multiplex-per-connection 500"
        ./mtg run $client_secret $proxy_tag -b 0.0.0.0:$port --multiplex-per-connection 500
    else
        domain_arg=""
        [[ -n "$domain" ]] && domain_arg="--domain $domain"
        echo " ./mtproto-proxy -u nobody -p $web_port -H $port -S $secret --aes-pwd proxy-secret proxy-multi.conf -M $workerman $tag_arg $domain_arg $nat_info"
        ./mtproto-proxy -u nobody -p $web_port -H $port -S $secret --aes-pwd proxy-secret proxy-multi.conf -M $workerman $tag_arg $domain_arg $nat_info
    fi
    
}

stop_mtp() {
    if is_systemd_managed; then
        systemctl stop ${SERVICE_NAME}.service
        echo -e "已停止 systemd 服务 ${SERVICE_NAME}"
        return
    fi
    if [ -f $pid_file ]; then
        local pid=$(cat $pid_file)
        pid_exists $pid
        if [[ $? == 1 ]]; then
            kill -9 $pid
        fi
        rm -f $pid_file
    fi
}

fix_mtp() {
    if [ $(id -u) != 0 ]; then
        echo -e "> ※ (该功能仅限 root 用户执行)"
        exit 1
    fi

    print_line
    echo -e "> 开始清空防火墙规则/停止防火墙/卸载防火墙..."
    print_line

    if check_sys packageManager yum; then
        systemctl stop firewalld.service
        systemctl disable firewalld.service
        systemctl stop iptables
        systemctl disable iptables
        service stop iptables
        yum remove -y iptables
        yum remove -y firewalld
    elif check_sys packageManager apt; then
        iptables -F
        iptables -t nat -F
        iptables -P ACCEPT
        iptables -t nat -P ACCEPT
        service stop iptables
        apt-get remove -y iptables
        ufw disable
    fi

    print_line
    echo -e "> 开始安装/更新iproute2..."
    print_line

    if check_sys packageManager yum; then
        yum install -y epel-release
        yum update -y
        yum install -y iproute
    elif check_sys packageManager apt; then
        apt-get install -y epel-release
        apt-get update -y
        apt-get install -y iproute2
    fi

    echo -e "< 处理完毕，如有报错忽略即可..."
    echo -e "< 如遇到端口冲突，请自行关闭相关程序"
}

SERVICE_NAME="mtproxy"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"

enable_autostart() {
    if [ $(id -u) != 0 ]; then
        echo -e "> ※ (该功能仅限 root 用户执行)"
        exit 1
    fi

    if command -v systemctl >/dev/null 2>&1; then
        # 清理旧的手动后台进程，避免端口冲突
        if [ -f $pid_file ]; then
            local opid=$(cat $pid_file)
            pid_exists $opid
            [[ $? == 1 ]] && kill -9 $opid 2>/dev/null
            rm -f $pid_file
        fi
        cat >"$SERVICE_FILE" <<EOF
[Unit]
Description=MTProxy Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$WORKDIR
ExecStart=/bin/bash $WORKDIR/mtproxy.sh run-fg
Restart=on-failure
RestartSec=5
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable ${SERVICE_NAME}.service
        systemctl restart ${SERVICE_NAME}.service
        echo -e "开机自启已开启 (目录: $WORKDIR)"
        echo -e "服务管理: systemctl status|stop|restart ${SERVICE_NAME}"
    else
        (crontab -l 2>/dev/null | grep -v "$WORKDIR/mtproxy.sh start"; echo "@reboot /bin/bash $WORKDIR/mtproxy.sh start") | crontab -
        echo -e "已通过 cron @reboot 设置开机自启 (目录: $WORKDIR)"
        run_mtp
    fi
}

disable_autostart() {
    if [ $(id -u) != 0 ]; then
        echo -e "> ※ (该功能仅限 root 用户执行)"
        exit 1
    fi

    if command -v systemctl >/dev/null 2>&1 && [ -f "$SERVICE_FILE" ]; then
        systemctl stop ${SERVICE_NAME}.service
        systemctl disable ${SERVICE_NAME}.service
        rm -f "$SERVICE_FILE"
        systemctl daemon-reload
        echo -e "systemd 开机自启已关闭"
    fi
    crontab -l 2>/dev/null | grep -v "$WORKDIR/mtproxy.sh start" | crontab -
    echo -e "cron 开机自启已清除"
}

param=$1
if [[ "start" == $param ]]; then
    echo "即将：启动脚本"
    run_mtp
elif [[ "stop" == $param ]]; then
    echo "即将：停止脚本"
    stop_mtp
elif [[ "debug" == $param ]]; then
    echo "即将：调试运行"
    debug_mtp
elif [[ "restart" == $param ]]; then
    stop_mtp
    run_mtp
elif [[ "fix" == $param ]]; then
    fix_mtp
elif [[ "build" == $param ]]; then
    build_mtproto
elif [[ "autostart" == $param ]] || [[ "enable" == $param ]]; then
    enable_autostart
elif [[ "noautostart" == $param ]] || [[ "disable" == $param ]]; then
    disable_autostart
elif [[ "run-fg" == $param ]] || [[ "foreground" == $param ]]; then
    run_mtp_foreground
else
    if [ ! -f "$WORKDIR/mtp_config" ] && [ ! -f "$WORKDIR/mtproto-proxy" ]; then
        echo "MTProxyTLS一键安装运行绿色脚本"
        print_line
        install
        config_mtp
        print_line
        enable_autostart
        print_line
        sleep 2
        info_mtp
    else
        [ ! -f "$WORKDIR/mtp_config" ] && config_mtp
        echo "MTProxyTLS一键安装运行绿色脚本"
        print_line
        info_mtp
        [ $(id -u) == 0 ] && enable_autostart
        print_line
        echo -e "脚本源码：https://github.com/ellermister/mtproxy"
        echo -e "配置文件: $WORKDIR/mtp_config"
        echo -e "卸载方式：直接删除当前目录下文件即可"
        echo "使用方式:"
        echo -e "\t启动服务 bash $0 start"
        echo -e "\t调试运行 bash $0 debug"
        echo -e "\t停止服务 bash $0 stop"
        echo -e "\t重启服务 bash $0 restart"
        echo -e "\t修复常见问题 bash $0 fix"
        echo -e "\t开启开机自启 bash $0 autostart"
        echo -e "\t关闭开机自启 bash $0 noautostart"
    fi
fi
