# -*- coding: utf-8 -*-
"""mouse-battery.py — 鼠标电量统一读取（默认一次只读一只鼠标）

用法:
  py mouse-battery.py --tsv [--provider auto|razer|logitech|off]
  py mouse-battery.py --list [--provider auto|razer]
  py mouse-battery.py [--provider ...]     # 人类可读

--tsv 输出: percent<TAB>raw<TAB>name
--provider auto: 按 PROVIDERS 顺序找第一只读得到的鼠标（不要求品牌）
其它品牌/型号: 在 PROVIDERS 里加一个 {label, detect(), read()} 即可；
新的雷蛇型号只需把 PID 加进 RAZER_PIDS。

已实现: razer — Razer HID feature report（OpenRazer 90 字节电池查询，
        cmd class 0x02 / id 0x07, transaction 0x1F；Viper V2 Pro 实测）
logitech: 只留了检测入口，HID++ 读取还没实现。
"""
import sys
import time

import hid

RAZER_VID = 0x1532
RAZER_PIDS = (0x00A5, 0x00A6)  # Viper V2 Pro: 无线接收器 / 有线


def _razer_report():
    header = [0x00, 0x1F, 0x00, 0x00, 0x00, 0x02, 0x07, 0x80]
    crc = 0
    for b in header[2:]:
        crc ^= b
    return bytes([0x00] + header + [0] * 80 + [crc, 0])


def _razer_detect():
    out = []
    for d in hid.enumerate():
        if d.get('vendor_id') == RAZER_VID and d.get('product_id') in RAZER_PIDS \
                and d.get('usage_page') == 0x01 and d.get('usage') == 0x02:
            out.append(d)
    return out


def _razer_read(devpath):
    dev = hid.device()
    try:
        dev.open_path(devpath)
        dev.send_feature_report(_razer_report())
        time.sleep(0.34)
        res = dev.get_feature_report(0, 91)
        if res and len(res) > 10:
            raw = res[10]
            return (round(raw / 255 * 100), raw)
    finally:
        dev.close()
    return None


def _logitech_detect():
    out = []
    for d in hid.enumerate():
        if d.get('vendor_id') == 0x046D and d.get('usage_page') == 0xFF00:
            out.append(d)
    return out


def _logitech_read(devpath):
    return None


PROVIDERS = {
    'razer': {'label': '雷蛇 HID', 'detect': _razer_detect, 'read': _razer_read},
    'logitech': {'label': '罗技 HID++（未适配）', 'detect': _logitech_detect, 'read': _logitech_read},
}


def pick(provider):
    """返回 (provider_key, device_dict, (percent, raw))；一次只取第一只成功的。"""
    keys = [provider] if provider in PROVIDERS else [k for k in ('razer', 'logitech')]
    for k in keys:
        p = PROVIDERS[k]
        for d in p['detect']():
            try:
                r = p['read'](d['path'])
            except Exception:
                r = None
            if r:
                return k, d, r
    return None, None, None


def main():
    args = sys.argv[1:]
    provider = 'auto'
    mode = 'human'
    for i, a in enumerate(args):
        if a == '--provider' and i + 1 < len(args):
            provider = args[i + 1]
        elif a == '--tsv':
            mode = 'tsv'
        elif a == '--list':
            mode = 'list'

    if mode == 'list':
        keys = [provider] if provider in PROVIDERS else list(PROVIDERS)
        found = False
        for k in keys:
            for d in PROVIDERS[k]['detect']():
                name = d.get('product_string') or ''
                print('%s\t%s\tvid=%04x pid=%04x' % (k, name, d.get('vendor_id', 0), d.get('product_id', 0)))
                found = True
        if not found:
            print('没检测到鼠标设备')
            sys.exit(1)
        return

    if provider == 'off':
        sys.exit(1)

    k, d, r = pick(provider)
    if not r:
        sys.exit(1)
    name = (d.get('product_string') or '').strip() or PROVIDERS[k]['label']
    pct, raw = r
    if mode == 'tsv':
        print('%d\t%d\t%s' % (pct, raw, name))
    else:
        print('%s (%s): 电量 %d%%（raw %d）' % (name, k, pct, raw))


if __name__ == '__main__':
    main()
