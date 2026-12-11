#!/bin/bash
# 批量部署OpenVPN脚本

set -e

##begin 添加颜色变量和计时
start_time=$(date +%s)
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'
##end

echo -e "${GREEN}=== 开始批量部署OpenVPN ===${NC}"

# 检查参数
if [ $# -eq 0 ]; then
	    echo -e "${RED}用法: $0 <Ansible inventory文件>${NC}"
	        echo -e "${YELLOW}示例: $0 ansible_inventory.ini${NC}"
		    exit 1
fi

INVENTORY_FILE=$1

# 检查inventory文件是否存在
if [ ! -f "$INVENTORY_FILE" ]; then
	    echo -e "${RED}错误: Ansible inventory文件 $INVENTORY_FILE 不存在${NC}"
	        exit 1
fi

# 创建Ansible playbook
echo -e "${BLUE}1. 创建OpenVPN部署playbook...${NC}"
cat > deploy_openvpn.yml << 'EOF'
---
- name: 批量部署OpenVPN
  hosts: openvpn_servers
  become: yes
  vars:
    openvpn_script_url: "https://raw.githubusercontent.com/zhangcun1113/openvpn-deploy/refs/heads/main/openvpn-install.sh"
    client_name: "client"

  tasks:
    - name: 安装必要依赖
      package:
        name:
          - curl
          - wget
          - git
        state: present
      when: ansible_os_family == "Debian"

    - name: 安装必要依赖 (CentOS)
      package:
        name:
          - curl
          - wget
          - git
        state: present
      when: ansible_os_family == "RedHat"

    - name: 部署前停自动更新并释放 apt 锁（脚本 apt 优先）
      shell: |
        systemctl stop unattended-upgrades apt-daily.service apt-daily-upgrade.service 2>/dev/null || true
        # 主动杀掉仍占用 dpkg/apt 锁的进程（如正在运行的自动升级），让脚本的 apt install 优先
        fuser -k /var/lib/dpkg/lock-frontend 2>/dev/null || true
        fuser -k /var/lib/apt/lists/lock 2>/dev/null || true
        sleep 2
        dpkg --configure -a 2>/dev/null || true

    - name: 下载OpenVPN安装脚本
      get_url:
        url: "{{ openvpn_script_url }}"
        dest: "/tmp/openvpn-install.sh"
        mode: '0755'

    - name: 执行OpenVPN自动安装
      shell: |
        export AUTO_INSTALL=y
        export APPROVE_INSTALL=y
        export APPROVE_IP=y
        export IPV6_SUPPORT=n
        export PORT_CHOICE=3
        export PROTOCOL_CHOICE=1
        export DNS=1
        export COMPRESSION_ENABLED=n
        export CUSTOMIZE_ENC=n
        export CLIENT={{ client_name }}
        export PASS=1
        /tmp/openvpn-install.sh
      args:
        executable: /bin/bash

    - name: 校验部署完整性
      shell: |
        command -v openvpn >/dev/null 2>&1 || { echo "ERROR: openvpn 未安装"; exit 1; }
        test -s /etc/openvpn/tls-crypt.key || test -s /etc/openvpn/tls-auth.key || { echo "ERROR: tls 密钥缺失"; exit 2; }
        grep -q "BEGIN OpenVPN Static key" /root/{{ client_name }}.ovpn || { echo "ERROR: client.ovpn 缺少 tls 密钥块"; exit 3; }
        systemctl is-active openvpn@server >/dev/null 2>&1 || systemctl is-active openvpn-server@server >/dev/null 2>&1 || { echo "ERROR: openvpn 服务未运行"; exit 4; }
        echo "部署校验通过"

    - name: 下载客户端配置
      fetch:
        src: "/root/{{ client_name }}.ovpn"
        dest: "ovpn_configs/{{ inventory_hostname }}_{{ client_name }}.ovpn"
        flat: yes

- name: 合并所有客户端配置
  hosts: localhost
  connection: local
  tasks:
    - name: 创建合并脚本
      copy:
        dest: merge_ovpn.sh
        content: |
          #!/bin/bash
          CONFIG_DIR="ovpn_configs"
          OUTPUT_FILE="client-all.ovpn"
          
          echo "开始合并OpenVPN配置..."
          rm -f "$OUTPUT_FILE"
          
          count=1
          for config in "$CONFIG_DIR"/*.ovpn; do
            if [ -f "$config" ]; then
              echo "----------$count" >> "$OUTPUT_FILE"
              cat "$config" >> "$OUTPUT_FILE"
              echo -e "\n" >> "$OUTPUT_FILE"
              count=$((count+1))
            fi
          done
          
          echo "合并完成! 总共合并了 $((count-1)) 个配置"
          echo "输出文件: $OUTPUT_FILE"
          cp client-all.ovpn ./vpn.txt
        mode: '0755'

    - name: 执行合并
      shell: ./merge_ovpn.sh

    - name: 显示合并结果
      command: cat client-all.ovpn
      register: merged_config

    - name: 显示合并的配置
      debug:
        msg: "{{ merged_config.stdout }}"
EOF

echo -e "${BLUE}2. 开始部署OpenVPN...${NC}"
ansible-playbook -i "$INVENTORY_FILE" deploy_openvpn.yml

echo -e "${BLUE}3. 创建卸载脚本...${NC}"
cat > uninstall_openvpn.yml << 'EOF'
---
- name: 卸载OpenVPN
  hosts: openvpn_servers
  become: yes
  tasks:
    - name: 执行卸载
      shell: |
        if [ -f /tmp/openvpn-install.sh ]; then
          printf "3\ny\n" | /tmp/openvpn-install.sh
        else
          curl -sSL https://raw.githubusercontent.com/angristan/openvpn-install/master/openvpn-install.sh -o /tmp/openvpn-install.sh
          chmod +x /tmp/openvpn-install.sh
          printf "3\ny\n" | /tmp/openvpn-install.sh
        fi
      args:
        executable: /bin/bash
EOF

echo -e "${BLUE}4. 创建管理脚本...${NC}"
cat > manage_openvpn.sh << 'EOF'
#!/bin/bash
# OpenVPN管理脚本

case "$1" in
    status)
        ansible -i ansible_inventory.ini openvpn_servers -m shell -a "systemctl status openvpn@server.service"
        ;;
    start)
        ansible -i ansible_inventory.ini openvpn_servers -m shell -a "systemctl start openvpn@server.service"
        ;;
    stop)
        ansible -i ansible_inventory.ini openvpn_servers -m shell -a "systemctl stop openvpn@server.service"
        ;;
    restart)
        ansible -i ansible_inventory.ini openvpn_servers -m shell -a "systemctl restart openvpn@server.service"
        ;;
    uninstall)
        echo "正在卸载OpenVPN..."
        ansible-playbook -i ansible_inventory.ini uninstall_openvpn.yml
		rm -rf ansible_inventory.ini client-all.ovpn deploy_openvpn.yml manage_openvpn.sh merge_ovpn.sh ovpn_configs uninstall_openvpn.yml vpn.txt
        ;;
    *)
        echo "用法: $0 {status|start|stop|restart|uninstall}"
        exit 1
        ;;
esac
EOF

chmod +x manage_openvpn.sh

##begin 计算并显示用时
end_time=$(date +%s)
total_time=$((end_time - start_time))
minutes=$((total_time / 60))
seconds=$((total_time % 60))
##end

echo -e "${GREEN}=== OpenVPN部署完成 ===${NC}"
echo -e "${YELLOW}总用时: ${minutes}分${seconds}秒${NC}"
echo ""
echo -e "${BLUE}可用命令:${NC}"
echo -e "  ${GREEN}./manage_openvpn.sh status${NC}    # 查看状态"
echo -e "  ${GREEN}./manage_openvpn.sh start${NC}     # 启动服务"
echo -e "  ${GREEN}./manage_openvpn.sh stop${NC}      # 停止服务"
echo -e "  ${GREEN}./manage_openvpn.sh restart${NC}   # 重启服务"
echo -e "  ${GREEN}./manage_openvpn.sh uninstall${NC} # 卸载OpenVPN"
echo ""
echo -e "${BLUE}合并的客户端配置文件: ${GREEN}./vpn.txt${NC}"

sz ./vpn.txt
