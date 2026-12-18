package com.sunflya.routerfinder;

import android.content.Context;
import android.net.wifi.WifiManager;

import java.io.BufferedReader;
import java.io.FileReader;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetAddress;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;

/**
 * 局域网 IP 冲突检测。
 *
 * 原理：主动向网段内每个 IP 发一个空 UDP 包，促使内核做 ARP 解析；
 * 多轮采样 /proc/net/arp，统计每个 IP 出现过的 MAC 集合。
 *  - 同一 IP 对应多个 MAC  → IP 冲突（高危）
 *  - 同一 MAC 出现在多个 IP → MAC 多 IP（提示）
 *  - 本机 IP 被别的 MAC 认领 → 本机地址被占用（高危）
 *
 * 注意：普通权限下无法发送原始 ARP 帧，因此依赖内核 ARP 缓存，
 * 对"静默"设备或已固化缓存的冲突可能无法发现，属于启发式检测。
 */
public final class IPConflictScanner {
    private IPConflictScanner() {}

    public enum Kind {
        IP_CLASH("IP 冲突"),
        MAC_MULTI_IP("MAC 多 IP"),
        SELF_CONFLICT("本机 IP 被占用");

        public final String label;
        Kind(String label) { this.label = label; }
    }

    public static class Conflict {
        public Kind kind;
        public String ip;
        public List<String> macs = new ArrayList<>();

        public boolean isCritical() { return kind != Kind.MAC_MULTI_IP; }

        public String title() {
            switch (kind) {
                case IP_CLASH:      return ip + " 被 " + macs.size() + " 个 MAC 同时认领";
                case MAC_MULTI_IP:  return (macs.isEmpty() ? "?" : macs.get(0)) + " 出现在 " + ip + " 等多个 IP";
                case SELF_CONFLICT: return "本机地址 " + ip + " 被其他设备占用";
                default: return ip;
            }
        }

        public String detail() {
            switch (kind) {
                case IP_CLASH:
                    return "同一个 IP 在采样中对应了多个网卡地址，典型的静态 IP 冲突或 ARP 欺骗。";
                case MAC_MULTI_IP:
                    return "同一个网卡出现在多个 IP 上，可能是单网卡多 IP / 虚拟机，也可能是 MAC 克隆。";
                case SELF_CONFLICT:
                    return "ARP 表里本机 IP 对应的 MAC 与本机真实 MAC 不一致，说明有人冒用了本机地址。";
                default: return "";
            }
        }
    }

    public static class Report {
        public List<Conflict> conflicts = new ArrayList<>();
        public int checkedIPs = 0;
        public int arpEntries = 0;
        public String localIP = "";
        public String localMAC;
        public String diagnostic = "";
    }

    public interface Progress {
        void onProgress(double value, String text);
    }

    /** 读取内核 ARP 缓存：IP -> MAC（已大写，过滤未完成条目） */
    public static Map<String, String> readArp() {
        Map<String, String> map = new HashMap<>();
        try (BufferedReader r = new BufferedReader(new FileReader("/proc/net/arp"))) {
            String line = r.readLine(); // header
            while ((line = r.readLine()) != null) {
                String[] p = line.trim().split("\\s+");
                // IP, HW type, Flags, MAC, Mask, Device
                if (p.length >= 4 && !"0x0".equals(p[2])
                        && !"00:00:00:00:00:00".equalsIgnoreCase(p[3])) {
                    map.put(p[0], p[3].toUpperCase(Locale.US));
                }
            }
        } catch (Exception ignored) { }
        return map;
    }

    /** 读取本机 WiFi MAC（Android 6+ WifiManager 常返回 02:00:...，故回退读 sysfs） */
    private static String localMac(Context ctx) {
        try {
            WifiManager wm = (WifiManager) ctx.getApplicationContext()
                    .getSystemService(Context.WIFI_SERVICE);
            if (wm != null) {
                String s = wm.getConnectionInfo().getMacAddress();
                if (s != null && s.matches("(?i)[0-9a-f]{2}(:[0-9a-f]{2}){5}")
                        && !"02:00:00:00:00:00".equalsIgnoreCase(s)) {
                    return s.toUpperCase(Locale.US);
                }
            }
        } catch (Exception ignored) { }
        // 回退：直接读网卡地址
        for (String iface : new String[]{"wlan0", "wlan1"}) {
            try (BufferedReader r = new BufferedReader(new FileReader(
                    "/sys/class/net/" + iface + "/address"))) {
                String s = r.readLine();
                if (s != null) {
                    s = s.trim().toUpperCase(Locale.US);
                    if (s.matches("(?i)[0-9A-F]{2}(:[0-9A-F]{2}){5}")
                            && !"02:00:00:00:00:00".equals(s)) {
                        return s;
                    }
                }
            } catch (Exception ignored) { }
        }
        return null;
    }

    /** 发一个空 UDP 包到目标 IP（端口无需开放），促使内核做 ARP 解析 */
    private static void poke(String ip) {
        DatagramSocket socket = null;
        try {
            socket = new DatagramSocket();
            byte[] dummy = new byte[1];
            socket.send(new DatagramPacket(dummy, dummy.length,
                    InetAddress.getByName(ip), 9));
        } catch (Exception ignored) {
        } finally {
            if (socket != null) socket.close();
        }
    }

    public static Report detect(Context ctx, NetworkInfo info, int rounds, Progress progress) {
        Report report = new Report();
        report.localIP = info.ip;
        report.localMAC = localMac(ctx);

        List<String> candidates = new ArrayList<>();
        for (String ip : info.hostIps()) {
            if (!ip.equals(info.ip) && !ip.equals(info.netAddress)
                    && !ip.equals(info.broadcast)) {
                candidates.add(ip);
            }
        }
        // 把本机 IP 也纳入探测：参与"本机地址被占用"判定，也可能构成 IP 冲突
        candidates.add(info.ip);
        report.checkedIPs = candidates.size();
        Set<String> candidateSet = new HashSet<>(candidates);

        // ip -> 采样期间出现过的所有 MAC
        Map<String, Set<String>> observed = new HashMap<>();
        ExecutorService pool = Executors.newFixedThreadPool(96);

        for (int round = 1; round <= rounds; round++) {
            if (Thread.currentThread().isInterrupted()) break;

            List<Future<?>> tasks = new ArrayList<>();
            for (final String ip : candidates) {
                tasks.add(pool.submit(() -> poke(ip)));
            }
            for (Future<?> f : tasks) {
                try { f.get(); } catch (Exception ignored) { }
            }
            try { Thread.sleep(180); } catch (InterruptedException e) {
                Thread.currentThread().interrupt(); break;
            }

            Map<String, String> arp = readArp();
            report.arpEntries = arp.size();
            for (Map.Entry<String, String> e : arp.entrySet()) {
                if (candidateSet.contains(e.getKey())) {
                    Set<String> set = observed.get(e.getKey());
                    if (set == null) { set = new HashSet<>(); observed.put(e.getKey(), set); }
                    set.add(e.getValue().toUpperCase(Locale.US));
                }
            }
            if (progress != null) {
                progress.onProgress((double) round / rounds,
                        "第 " + round + "/" + rounds + " 轮采样 · ARP 表 " + arp.size() + " 条");
            }
        }
        pool.shutdownNow();

        // ---------- 分析 ----------

        // 1) 同一 IP 多个 MAC → IP 冲突
        for (Map.Entry<String, Set<String>> e : observed.entrySet()) {
            if (e.getValue().size() >= 2) {
                Conflict c = new Conflict();
                c.kind = Kind.IP_CLASH;
                c.ip = e.getKey();
                c.macs.addAll(e.getValue());
                Collections.sort(c.macs);
                report.conflicts.add(c);
            }
        }

        // 2) 同一 MAC 出现在多个 IP（提示级）
        Map<String, Set<String>> ipsByMac = new HashMap<>();
        for (Map.Entry<String, Set<String>> e : observed.entrySet()) {
            for (String mac : e.getValue()) {
                Set<String> set = ipsByMac.get(mac);
                if (set == null) { set = new LinkedHashSet<>(); ipsByMac.put(mac, set); }
                set.add(e.getKey());
            }
        }
        for (Map.Entry<String, Set<String>> e : ipsByMac.entrySet()) {
            if (e.getValue().size() >= 2) {
                Conflict c = new Conflict();
                c.kind = Kind.MAC_MULTI_IP;
                c.ip = String.join("、", e.getValue());
                c.macs.add(e.getKey());
                report.conflicts.add(c);
            }
        }

        // 3) 本机 IP 被占用
        if (report.localMAC != null) {
            Set<String> macs = observed.get(info.ip);
            if (macs != null) {
                Set<String> foreign = new HashSet<>(macs);
                foreign.remove(report.localMAC.toUpperCase(Locale.US));
                if (!foreign.isEmpty()) {
                    Conflict c = new Conflict();
                    c.kind = Kind.SELF_CONFLICT;
                    c.ip = info.ip;
                    c.macs.addAll(foreign);
                    Collections.sort(c.macs);
                    report.conflicts.add(c);
                }
            }
        }

        // 高危优先，再按 IP 排序
        Collections.sort(report.conflicts, (a, b) -> {
            if (a.isCritical() != b.isCritical()) return a.isCritical() ? -1 : 1;
            return a.ip.compareTo(b.ip);
        });

        int critical = 0;
        for (Conflict c : report.conflicts) if (c.isCritical()) critical++;
        if (report.arpEntries == 0) {
            report.diagnostic = "ARP 表为空：请确认已连 Wi-Fi、未开启 AP 隔离。";
        } else if (report.conflicts.isEmpty()) {
            report.diagnostic = "已采样 " + report.arpEntries + " 条 ARP 记录，未发现明显冲突。";
        } else {
            report.diagnostic = "发现 " + critical + " 项高危冲突、"
                    + (report.conflicts.size() - critical) + " 项提示。";
        }
        return report;
    }
}
