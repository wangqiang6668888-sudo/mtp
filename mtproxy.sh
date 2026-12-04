#!/bin/bash
WORKDIR=$(dirname $(readlink -f $0))
cd $WORKDIR
pid_file=$WORKDIR/pid/pid_mtproxy
CONFIG_DIR=$WORKDIR/mtp_config.d

sanitize_id() {
    echo "$1" | sed 's/[^0-9A-Za-z_.-]/_/g'
}

collect_config_files() {
    local files=()
    if [ -d "$CONFIG_DIR" ]; then
        for f in "$CONFIG_DIR"/*.conf; do
            [ -f "$f" ] && files+=("$f")
        done
    fi
    if [ ${#files[@]} -eq 0 ]; then
        [ -f "$WORKDIR/mtp_config" ] && files+=("$WORKDIR/mtp_config")
    fi
    echo "${files[@]}"
}

pid_file_for() {
    local bind_ip="$1"
    local port="$2"
    local secret_part="$3"
    local id
    if [ -n "$secret_part" ]; then
        id=$(sanitize_id "${bind_ip}_${port}_${secret_part:0:8}")
    else
        id=$(sanitize_id "${bind_ip}_${port}")
    fi
    echo "$WORKDIR/pid/pid_mtproxy_${id}"
}

generate_secret() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex 16
        return
    fi
    head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n'
}

update_secret_in_file() {
    local file="$1"
    local new_s="$2"
    sed -i "s/^secret=\"[^\"]*\"/secret=\"$new_s\"/" "$file"
}

validate_or_fix_secret() {
    local s_list="$1"
    local cfg="$2"
    local new_s_list=""
    local modified=0

    for s in $s_list; do
        if echo "$s" | grep -Eq '^[0-9a-fA-F]{32}$'; then
            new_s_list="$new_s_list $s"
        else
            local ns
            ns=$(generate_secret)
            new_s_list="$new_s_list $ns"
            modified=1
        fi
    done
    
    new_s_list=$(echo $new_s_list | sed 's/^ //')
    
    if [ $modified -eq 1 ]; then
        update_secret_in_file "$cfg" "$new_s_list"
        secret="$new_s_list"
    fi
    return 0
}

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
            apt install -y vim-common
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

check_port_listening() {
    local ip="$1"
    local p="$2"
    if ss -lnt 2>/dev/null | grep -q "${ip}:${p}"; then return 0; fi
    if netstat -lnt 2>/dev/null | grep -q "${ip}:${p}"; then return 0; fi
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
        [ -z "${input_port}" ] && input_port=${default_port}
        expr ${input_port} + 1 &>/dev/null
        if [ $? -eq 0 ]; then
            if [ ${input_port} -ge 1 ] && [ ${input_port} -le 65535 ] && [ ${input_port:0:1} != 0 ]; then
                echo
                echo "---------------------------"
                echo "port = ${input_port}"
                echo "---------------------------"
                echo
                break
            fi
        fi
        echo -e "[\033[33m错误\033[0m] 请重新输入一个客户端连接端口 [1-65535]"
    done

    # 管理端口
    while true; do
        default_manage=8888
        echo -e "请输入一个管理端口 [1-65535]"
        read -p "(默认端口: ${default_manage}):" input_manage_port
        [ -z "${input_manage_port}" ] && input_manage_port=${default_manage}
        expr ${input_manage_port} + 1 &>/dev/null
        if [ $? -eq 0 ] && [ $input_manage_port -ne $input_port ]; then
            if [ ${input_manage_port} -ge 1 ] && [ ${input_manage_port} -le 65535 ] && [ ${input_manage_port:0:1} != 0 ]; then
                echo
                echo "---------------------------"
                echo "manage port = ${input_manage_port}"
                echo "---------------------------"
                echo
                break
            fi
        fi
        echo -e "[\033[33m错误\033[0m] 请重新输入一个管理端口 [1-65535]"
    done

    # domain (留空可禁用FakeTLS)
    while true; do
        default_domain=""
        echo -e "请输入一个需要伪装的域名（留空禁用FakeTLS）："
        read -p "(默认留空):" input_domain
        input_domain=${input_domain}
        if [ -z "${input_domain}" ]; then
            echo
            echo "---------------------------"
            echo "伪装域名 = <未设置，禁用FakeTLS>"
            echo "---------------------------"
            echo
            break
        fi
        http_code=$(curl -I -m 10 -o /dev/null -s -w %{http_code} $input_domain)
        if [ $http_code -eq "200" ] || [ $http_code -eq "302" ] || [ $http_code -eq "301" ]; then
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
    secret=$(head -c 16 /dev/urandom | xxd -ps)

    # proxy tag
    while true; do
        default_tag=""
        echo -e "请输入你需要推广的TAG："
        echo -e "若没有,请联系 @MTProxybot 进一步创建你的TAG, 可能需要信息如下："
        echo -e "IP: ${public_ip}"
        echo -e "PORT: ${input_port}"
        echo -e "SECRET(可以随便填): ${secret}"
        read -p "(留空则跳过):" input_tag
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
    if ! echo "$secret" | grep -Eq '^[0-9a-fA-F]{32}$'; then
        secret=$(generate_secret)
    fi
    cat >./mtp_config <<EOF
#!/bin/bash
secret="${secret}"
port=${input_port}
web_port=${input_manage_port}
domain="${input_domain}"
proxy_tag="${input_tag}"
# 可选：绑定本机指定IP（留空表示全部接口）。如需多IP同端口，请为每个IP创建独立配置文件于 ./mtp_config.d/ 下，并设置 bind_ip、web_port、secret。
# secret可设置多个，使用空格分隔。
bind_ip=""
EOF
    echo -e "配置已经生成完毕!"
}

status_mtp() {
    local running=0
    if [ -d "$WORKDIR/pid" ]; then
        for f in "$WORKDIR"/pid/pid_mtproxy_*; do
            [ -f "$f" ] || continue
            pid_exists "$(cat "$f")"
            if [[ $? == 1 ]]; then
                running=1
                break
            fi
        done
    fi
    if [ $running -eq 1 ]; then return 1; else return 0; fi
}

info_mtp() {
    status_mtp
    if [ $? != 1 ]; then
        echo -e "TMProxy+TLS代理: \033[33m已停止\033[0m"
        return
    fi
    local cfgs
    cfgs=( $(collect_config_files) )
    for cfg in "${cfgs[@]}"; do
        [ -f "$cfg" ] || continue
        . "$cfg"
        public_ip=$(get_ip_public)
        local bind_show="$bind_ip"
        [ -z "$bind_show" ] && bind_show="0.0.0.0"
        echo -e "实例：\033[36m${bind_show}:${port}\033[0m \t状态：\033[32m运行中\033[0m"
        echo -e "服务器IP：\033[31m$public_ip\033[0m"
        echo -e "服务器端口：\033[31m$port\033[0m"
        for s in $secret; do
        client_secret="${s}"
        if [ -n "$domain" ]; then
            domain_hex=$(xxd -pu <<<$domain | sed 's/0a//g')
            client_secret="ee${s}${domain_hex}"
        fi
        echo -e "MTProxy Secret:  \033[31m$client_secret\033[0m"
        echo -e "TG一键链接: https://t.me/proxy?server=${public_ip}&port=${port}&secret=${client_secret}"
        echo -e "TG一键链接: tg://proxy?server=${public_ip}&port=${port}&secret=${client_secret}"
        print_line
    done
    done
}

run_mtp() {
    cd $WORKDIR
    status_mtp
    if [ $? == 1 ]; then
        echo -e "提醒：\033[33mMTProxy已经运行，请勿重复运行!\033[0m"
    else
        local cfgs
        cfgs=( $(collect_config_files) )
        for cfg in "${cfgs[@]}"; do
            [ -f "$cfg" ] || continue
            mtg_provider=$(get_mtg_provider)
            . "$cfg"
            validate_or_fix_secret "$secret" "$cfg"
            local bind_target
            bind_target="${bind_ip:-0.0.0.0}:$port"
            if [[ "$mtg_provider" == "mtg" ]];then
                local s_list=($secret)
                if [ ${#s_list[@]} -gt 1 ]; then
                    echo -e "[\033[33m警告\033[0m] MTG (Go版) 仅支持单密钥，将仅使用第一个密钥。"
                fi
                local s=${s_list[0]}
                
                client_secret="${s}"
                if [ -n "$domain" ]; then
                    domain_hex=$(xxd -pu <<<$domain | sed 's/0a//g')
                    client_secret="ee${s}${domain_hex}"
                fi
                ./mtg run $client_secret $proxy_tag -b "$bind_target" --multiplex-per-connection 500 >/dev/null 2>&1 &
                
                local last_pid=$!
                local pf
                pf=$(pid_file_for "${bind_ip:-0.0.0.0}" "$port")
                echo $last_pid > "$pf"
            else
                curl -s https://core.telegram.org/getProxyConfig -o proxy-multi.conf
                nat_info=$(get_nat_ip_param)
                workerman=$(get_cpu_core)
                tag_arg=""
                [[ -n "$proxy_tag" ]] && tag_arg="-P $proxy_tag"
                domain_arg=""
                [[ -n "$domain" ]] && domain_arg="--domain $domain"
                addr_arg=""
                [[ -n "$bind_ip" ]] && addr_arg="--address $bind_ip"
                
                secret_args=""
                for s in $secret; do
                    secret_args="$secret_args -S $s"
                done
                
                ./mtproto-proxy -u nobody -p $web_port -H $port $addr_arg $secret_args --aes-pwd proxy-secret proxy-multi.conf -M $workerman $tag_arg $domain_arg $nat_info >/dev/null 2>&1 &
                
                local last_pid=$!
                local pf
                pf=$(pid_file_for "${bind_ip:-0.0.0.0}" "$port")
                echo $last_pid > "$pf"
            fi
            sleep 2
            check_port_listening "${bind_ip:-0.0.0.0}" "$port"
            if [ $? != 0 ]; then
                echo -e "[\033[33m警告\033[0m] ${bind_ip:-0.0.0.0}:$port 未监听，可能启动失败或被防火墙阻止"
            fi
            check_outbound
            if [ $? != 0 ]; then
                echo -e "[\033[33m警告\033[0m] 无法访问 Telegram 网络，可能被上游阻断"
            fi
        done
        info_mtp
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
        local s_list=($secret)
        if [ ${#s_list[@]} -gt 1 ]; then
             echo -e "[\033[33m警告\033[0m] MTG (Go版) 仅支持单密钥，将仅使用第一个密钥。"
        fi
        local s=${s_list[0]}

        client_secret="${s}"
        if [ -n "$domain" ]; then
            domain_hex=$(xxd -pu <<<$domain | sed 's/0a//g')
            client_secret="ee${s}${domain_hex}"
        fi
        echo " ./mtg run $client_secret $proxy_tag -b 0.0.0.0:$port --multiplex-per-connection 500"
        ./mtg run $client_secret $proxy_tag -b 0.0.0.0:$port --multiplex-per-connection 500
    else
        domain_arg=""
        [[ -n "$domain" ]] && domain_arg="--domain $domain"
        
        secret_args=""
        for s in $secret; do
            secret_args="$secret_args -S $s"
        done
        
        echo " ./mtproto-proxy -u nobody -p $web_port -H $port $secret_args --aes-pwd proxy-secret proxy-multi.conf -M $workerman $tag_arg $domain_arg $nat_info"
        ./mtproto-proxy -u nobody -p $web_port -H $port $secret_args --aes-pwd proxy-secret proxy-multi.conf -M $workerman $tag_arg $domain_arg $nat_info
    fi
    
}

stop_mtp() {
    local any=0
    for f in "$WORKDIR"/pid/pid_mtproxy_*; do
        [ -f "$f" ] || continue
        local pid
        pid=$(cat "$f")
        kill -9 $pid 2>/dev/null
        rm -f "$f"
        any=1
    done
    if [ $any -eq 0 ] && [ -f "$pid_file" ]; then
        local pid
        pid=$(cat $pid_file)
        kill -9 $pid 2>/dev/null
        rm -f "$pid_file"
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

add_secret_cmd() {
    local cfg="$1"
    [ -z "$cfg" ] && cfg="$WORKDIR/mtp_config"
    
    if [ ! -f "$cfg" ]; then
        echo -e "[\033[33m错误\033[0m] 配置文件 $cfg 不存在!"
        exit 1
    fi
    
    local new_s
    new_s=$(generate_secret)
    
    # 获取旧的 secret
    local old_secret=$(grep '^secret="' "$cfg" | cut -d'"' -f2)
    local final_secret="$old_secret $new_s"
    
    # 去除首尾空格
    final_secret=$(echo $final_secret | sed 's/^ *//;s/ *$//')
    
    update_secret_in_file "$cfg" "$final_secret"
    
    echo -e "已添加新密钥: \033[32m$new_s\033[0m"
    echo -e "配置文件: $cfg"
    echo -e "请执行 \033[33mbash $0 restart\033[0m 重启服务以生效"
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
elif [[ "add" == $param ]]; then
    add_secret_cmd "$2"
elif [[ "build" == $param ]]; then
    build_mtproto
else
    if [ ! -f "$WORKDIR/mtp_config" ] && [ ! -f "$WORKDIR/mtproto-proxy" ]; then
        echo "MTProxyTLS一键安装运行绿色脚本"
        print_line
        install
        config_mtp
        run_mtp
    else
        [ ! -f "$WORKDIR/mtp_config" ] && config_mtp
        echo "MTProxyTLS一键安装运行绿色脚本"
        print_line
        info_mtp
        print_line
        echo -e "脚本源码：https://github.com/ellermister/mtproxy"
        echo -e "配置文件: $WORKDIR/mtp_config"
        echo -e "多IP同端口：可在 $CONFIG_DIR 下创建多个 .conf 文件，每个文件形如 mtp_config，额外设置 bind_ip；不同实例可共用同一端口，但需确保各自 web_port、secret、proxy_tag 独立。"
        echo -e "多密钥：在 secret 中填入多个32位密钥，使用空格分隔（仅限 mtproto-proxy/C版）。"
        echo -e "卸载方式：直接删除当前目录下文件即可"
        echo "使用方式:"
        echo -e "\t启动服务 bash $0 start"
        echo -e "\t调试运行 bash $0 debug"
        echo -e "\t停止服务 bash $0 stop"
        echo -e "\t重启服务 bash $0 restart"
        echo -e "\t添加密钥 bash $0 add [config_file]"
        echo -e "\t修复常见问题 bash $0 fix"
    fi
fi
