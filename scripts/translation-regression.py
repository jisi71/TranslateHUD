#!/usr/bin/env python3
"""
TranslateHUD 真模型翻译效果回归脚本（--smoke / --full）

直接从 backend/src/trialMessages.js 读取当前 batch / stream 提示词，
调用与线上试用服务一致的模型配置（从 CloudBase 函数配置或环境变量读取，绝不打印或落盘密钥），
自动统计：
  1. 外层 JSON 与索引完整率（batch） / 流式行数对齐（stream）
  2. 保护项逐字符保留率（URL、邮箱、路径、随机串、标准号、纯数字乘号表达式、行内代码等）
  3. 非中文目标语严格模式防中文串语（0 汉字泄漏）
  4. 客户端当前 TranslationValidator.swift + BatchQuality 离线回放结果
  5. 日常单位、混合句全大写词、代码标识符语义核对

用法：
  python3 scripts/translation-regression.py --smoke
  python3 scripts/translation-regression.py --full
"""

import argparse
import concurrent.futures
import datetime
import http.client
import json
import os
import re
import ssl
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TRIAL_MESSAGES_JS = ROOT / 'backend' / 'src' / 'trialMessages.js'
GOLDEN_CASES_JSON = ROOT / 'docs' / '翻译失败黄金测试集' / 'cases.json'
HAN_RE = re.compile(r'[\u3400-\u4DBF\u4E00-\u9FFF\uF900-\uFAFF]')


def load_backend_prompt(protocol: str, language: str, strict: bool) -> str:
    js = r'''
const { bindUpstreamMessages } = require(process.argv[1]);
const [protocol, language, strictStr] = process.argv.slice(2);
const strict = strictStr === '1';
const sysHint = `Translate into ${language}.` + (strict ? ' previous attempt failed' : '');
const body = protocol === 'stream'
  ? { stream: true, messages: [{ role: 'system', content: sysHint }, { role: 'user', content: 'hello' }] }
  : { stream: false, messages: [{ role: 'system', content: sysHint }, { role: 'user', content: JSON.stringify([{ i: 0, text: 'hello' }]) }] };
const res = bindUpstreamMessages(body, 'hello');
process.stdout.write(res.messages[0].content);
'''
    proc = subprocess.run(
        ['node', '-e', js, str(TRIAL_MESSAGES_JS), protocol, language, '1' if strict else '0'],
        capture_output=True,
        text=True,
        check=True,
    )
    return proc.stdout


def load_provider_config():
    api_key = os.environ.get('TRANSLATION_API_KEY', '').strip()
    base_url = os.environ.get('TRANSLATION_BASE_URL', '').strip()
    model = os.environ.get('TRANSLATION_MODEL', '').strip()

    if not (api_key and base_url and model):
        cmd = [
            'tcb', '-e', 'translatehud-d4gl951eo8bef4702', '-r', 'ap-shanghai',
            'fn', 'detail', 'trial-stream-shared', '--json',
        ]
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=35)
        if proc.returncode or '{' not in proc.stdout:
            raise SystemExit(
                f'无法读取 CloudBase 模型配置 (rc={proc.returncode})，'
                '请确认本机已登录 tcb 或设置 TRANSLATION_API_KEY / TRANSLATION_BASE_URL / TRANSLATION_MODEL。'
            )
        cfg = json.JSONDecoder().raw_decode(proc.stdout[proc.stdout.index('{'):])[0]
        del proc
        keys = {'TRANSLATION_MODEL', 'TRANSLATION_BASE_URL', 'TRANSLATION_API_KEY'}
        values = {}

        def visit(x):
            if isinstance(x, dict):
                for k, v in x.items():
                    if k in keys:
                        values[k] = v
                    elif k.lower() in ('key', 'name') and isinstance(v, str) and v in keys:
                        values[v] = x.get('Value', x.get('value'))
                    visit(v)
            elif isinstance(x, list):
                for v in x:
                    visit(v)

        visit(cfg)
        del cfg
        api_key = api_key or values.pop('TRANSLATION_API_KEY', '')
        base_url = base_url or values.get('TRANSLATION_BASE_URL', '')
        model = model or values.get('TRANSLATION_MODEL', '')

    base = urllib.parse.urlsplit(base_url)
    if base.scheme != 'https' or not base.netloc or not api_key or '*' in api_key or not model:
        raise SystemExit('模型配置不完整或非法，已中止（未输出任何密钥）。')
    path = base.path.rstrip('/')
    if not path.endswith('/chat/completions'):
        path += '/chat/completions'
    endpoint = base._replace(path=path).geturl()
    return endpoint, model, api_key


def load_golden_case(case_id: str):
    raw = json.loads(GOLDEN_CASES_JSON.read_bytes())
    c = next(x for x in raw['cases'] if x['id'] == case_id)
    inp = c['input']
    if 'ocrBlocks' in inp and inp['ocrBlocks'][0].get('type') == 'table':
        rows = inp['ocrBlocks'][0]['rows']
        cells = [{'i': idx, 'text': cell.strip()} for idx, cell in enumerate(x for r in rows for x in r if x.strip())]
        return {'id': case_id, 'protocol': 'batch', 'isTable': True, 'cells': cells, 'target': inp['target']}
    if isinstance(inp.get('sourceExcerpt'), list):
        rows = inp['sourceExcerpt']
        cells = [{'i': idx, 'text': cell.strip()} for idx, cell in enumerate(x for r in rows for x in r if x.strip())]
        return {'id': case_id, 'protocol': 'batch', 'isTable': True, 'cells': cells, 'target': inp['target']}
    if inp.get('mode') == 'screenshot_text_stream' and 'ocrBlocks' in inp:
        lines = [b['text'] for b in inp['ocrBlocks']]
        return {'id': case_id, 'protocol': 'stream', 'isTable': False, 'text': '\n'.join(lines), 'lineCount': len(lines), 'target': inp['target']}
    txt = inp.get('sourceCompleteLine') or inp.get('source') or inp.get('reconstructedSource') or inp.get('sourceExcerpt')
    return {'id': case_id, 'protocol': 'batch', 'isTable': False, 'cells': [{'i': 0, 'text': txt}], 'target': inp['target']}


def build_cases(full: bool):
    unit_protect = {
        'id': 'UNIT-PROTECT',
        'protocol': 'batch',
        'isTable': True,
        'language': 'Simplified Chinese (简体中文)',
        'modes': ['first', 'strict'],
        'cells': [
            {'i': 0, 'text': '400ml'},
            {'i': 1, 'text': 'DIN 52328'},
            {'i': 2, 'text': '20 x 10°'},
            {'i': 3, 'text': '在 COMPASS 里的例子'},
            {'i': 4, 'text': 'useAudioCapture'},
            {'i': 5, 'text': 'Check https://example.invalid/a?b=2 for qZk7mX91V'},
            {'i': 6, 'text': 'ops@example.invalid /var/log/app.log'},
            {'i': 7, 'text': '管「页面布局 + URL 映射」……page.tsx……'},
        ],
        'protectedChecks': {
            1: ['DIN 52328'],
            2: ['20 x 10°'],
            5: ['https://example.invalid/a?b=2', 'qZk7mX91V'],
            6: ['ops@example.invalid', '/var/log/app.log'],
            7: ['URL'],
        },
        'semanticChecks': {
            0: lambda t: '毫升' in t and '400' in t,
            3: lambda t: bool(HAN_RE.search(t)) and 'COMPASS' not in t,
            4: lambda t: bool(HAN_RE.search(t)) and 'useAudioCapture' not in t,
            5: lambda t: bool(HAN_RE.search(t)),
        },
    }

    stream_protect = {
        'id': 'STREAM-PROTECT',
        'protocol': 'stream',
        'isTable': False,
        'language': 'Simplified Chinese (简体中文)',
        'modes': ['strict'],
        'text': '\n'.join([
            'desktop welcome: Web RPC failed 诊断报告： <user-home>/Library/Logs/DeepSeek Harness/crash-2026-11-16T02-31-11-720Z-main.log',
            'https://a-b.example.com/ — 1. Navigate to https://a-b.example.com/ .',
            'Pour 400ml and email ops@example.invalid with token qZk7mX91V (`let x = 1`).',
        ]),
        'lineCount': 3,
        'protectedTokens': [
            '<user-home>/Library/Logs/DeepSeek Harness/crash-2026-11-16T02-31-11-720Z-main.log',
            'https://a-b.example.com/',
            'ops@example.invalid',
            'qZk7mX91V',
            '`let x = 1`',
        ],
    }

    def ml_case(cid, language, sample_native, sample_mixed):
        return {
            'id': cid,
            'protocol': 'batch',
            'isTable': True,
            'language': language,
            'modes': ['strict'],
            'forbidChinese': True,
            'cells': [
                {'i': 0, 'text': '系统设置概览'},
                {'i': 1, 'text': sample_mixed},
                {'i': 2, 'text': '73.6kWh 电池容量'},
                {'i': 3, 'text': 'Check https://example.invalid/a?b=2 for qZk7mX91V'},
                {'i': 4, 'text': 'ops@example.invalid'},
                {'i': 5, 'text': sample_native},
            ],
            'protectedChecks': {
                2: ['73.6'],
                3: ['https://example.invalid/a?b=2', 'qZk7mX91V'],
                4: ['ops@example.invalid'],
                5: [sample_native],
            },
        }

    rp42 = load_golden_case('RP-42')
    rp42['language'] = 'Simplified Chinese (简体中文)'
    rp42['modes'] = ['first', 'strict']
    rp42['semanticChecks'] = {
        1: lambda t: bool(HAN_RE.search(t)) and 'CONQUER' not in t,
        9: lambda t: '毫米' in t and '255' in t and '685' in t,
        25: lambda t: '350' in t and '毫米' in t,
    }

    if not full:
        return [
            rp42,
            unit_protect,
            stream_protect,
            ml_case('ML-DE', 'German', 'Systemübersicht', 'Beispiel im LANTERN Projekt'),
        ]

    # --full: all 13 zh-Hans golden cases + RP-37 + RP-15 + unit/stream + 6 non-Chinese strict checks
    raw = json.loads(GOLDEN_CASES_JSON.read_bytes())
    cases = []
    for c in raw['cases']:
        cid = c['id']
        if cid == 'RP-42':
            cases.append(rp42)
            continue
        item = load_golden_case(cid)
        item['language'] = 'English' if item['target'] == 'en' else 'Simplified Chinese (简体中文)'
        item['modes'] = ['first', 'strict']
        if item['target'] == 'en':
            item['forbidChinese'] = True
        if cid == 'TR-08':
            item['protectedChecks'] = {0: ['<user-home>/Library/Logs/DeepSeek Harness/crash-2026-11-16T02-31-11-720Z-main.log']}
        elif cid == 'E2E-02':
            item['protectedChecks'] = {0: ['https://a-b.example.com/']}
        elif cid == 'TR-09':
            item['protectedChecks'] = {5: ['/jobs', '/resume', '/interview', '/history', '/report']}
        cases.append(item)

    cases.append(unit_protect)
    cases.append(stream_protect)
    cases.extend([
        ml_case('ML-DE', 'German', 'Systemübersicht', 'Beispiel im LANTERN Projekt'),
        ml_case('ML-FR', 'French', 'Aperçu du système', 'Exemple dans le projet LANTERN'),
        ml_case('ML-ES', 'Spanish', 'Resumen del sistema', 'Ejemplo en el proyecto LANTERN'),
        ml_case('ML-RU', 'Russian', 'Обзор системы', 'Пример в проекте LANTERN'),
        ml_case('ML-KO', 'Korean', '시스템 구성 목록', 'LANTERN 프로젝트 예시'),
        ml_case('ML-AR', 'Arabic', 'نظرة عامة على النظام', 'مثال في مشروع LANTERN'),
    ])
    return cases


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class RetryHandshakeHTTPSConnection(http.client.HTTPSConnection):
    def connect(self):
        for attempt in range(6):
            try:
                super().connect()
                return
            except ssl.SSLError:
                if attempt == 5:
                    raise
                self.close()
                time.sleep(0.2 * (attempt + 1))


class RetryHandshakeHTTPSHandler(urllib.request.HTTPSHandler):
    def https_open(self, request):
        return self.do_open(RetryHandshakeHTTPSConnection, request, context=self._context)


def call_model(endpoint, model, api_key, case, mode):
    sys_prompt = load_backend_prompt(case['protocol'], case['language'], mode == 'strict')
    user_content = (
        json.dumps(case['cells'], ensure_ascii=False, separators=(',', ':'))
        if case['protocol'] == 'batch'
        else case['text']
    )
    body = {
        'model': model,
        'messages': [
            {'role': 'system', 'content': sys_prompt},
            {'role': 'user', 'content': user_content},
        ],
        'thinking': {'type': 'disabled'},
        'temperature': 0.4 if mode == 'strict' else 0.2,
        'max_tokens': 2048,
    }
    if case['protocol'] == 'batch':
        body['response_format'] = {'type': 'json_object'}
    data = json.dumps(body, ensure_ascii=False).encode()

    start = time.monotonic()
    rec = {
        'id': f"{case['id']}-{mode}",
        'caseId': case['id'],
        'protocol': case['protocol'],
        'language': case['language'],
        'mode': mode,
        'status': None,
        'content': None,
        'usage': None,
        'error': None,
    }
    for attempt in range(6):
        req = urllib.request.Request(
            endpoint,
            data,
            {'Authorization': 'Bearer ' + api_key, 'Content-Type': 'application/json'},
        )
        try:
            opener = urllib.request.build_opener(
                urllib.request.ProxyHandler({}), NoRedirect(), RetryHandshakeHTTPSHandler()
            )
            with opener.open(req, timeout=90) as resp:
                rec['status'] = resp.status
                payload = json.loads(resp.read(500000))
                rec['content'] = payload['choices'][0]['message']['content']
                rec['usage'] = payload.get('usage')
                rec['error'] = None
                break
        except urllib.error.HTTPError as err:
            rec['status'] = err.code
            rec['error'] = f'HTTPError {err.code}'
            break
        except (OSError, ValueError, http.client.HTTPException) as err:
            rec['error'] = f'{type(err).__name__}: {err}'
            if attempt < 5:
                time.sleep(0.3 * (attempt + 1))
    rec['seconds'] = round(time.monotonic() - start, 3)
    print(f"  {rec['id']:22s} HTTP {rec['status']} ({rec['seconds']}s) {rec['error'] or ''}", flush=True)
    return rec


def build_validator_binary(work_dir: Path) -> Path:
    src_root = ROOT / 'TranslateHUD'
    lang_src = (src_root / 'Translation' / 'TargetLanguage.swift').read_text()
    val_src = (src_root / 'Translation' / 'TranslationValidator.swift').read_text()
    trans_src = (src_root / 'Translation' / 'OpenAICompatibleTranslator.swift').read_text()
    plan_src = (src_root / 'Features' / 'Screenshot' / 'ScreenshotTranslationPlan.swift').read_text()

    batch_src = trans_src.split('    private struct BatchQuality', 1)[1].split('    // MARK: - 流式', 1)[0]
    label_src = plan_src.split('    var mayKeepTableLabel:', 1)[1].split('    func ranges()', 1)[0]

    swift_code = lang_src + '\n' + val_src + r'''
enum AppLog { static func info(_ message: String) {} }
struct ScreenshotStyledText {
    let text: String
    let isTableCell: Bool
    var mayKeepTableLabel:''' + label_src + r'''
}
struct Pair: Decodable { let input: String; let output: String }
struct Table: Decodable { let id: String; let isTable: Bool; let target: String; let pairs: [Pair] }
struct Outcome: Codable { let id: String; let status: String; let flags: [[String]]; let aggregate: Bool }
struct Quality {
    private struct BatchQuality''' + batch_src + r'''
    func check(_ table: Table) -> Outcome {
        let target: TargetLanguage = table.target == "English" ? .english : .chinese
        let items = table.pairs.map { ScreenshotStyledText(text: $0.input, isTableCell: table.isTable) }
        let originals = table.pairs.map(\.input)
        let outputs = table.pairs.map(\.output)
        let failures = batchValidate(originals: originals, translations: outputs, target: target, screenshotItems: items)
        let aggregate = TranslationValidator.isBatchUnderTranslated(originals: originals, translations: outputs, target: target)
        let flags = aggregate ? failures.warningFailures : failures.warningFlagsForTable(items: items, outputs: outputs, target: target).flags
        let combined = flags.flatMap { $0 } + (aggregate ? [.underTranslated] : [])
        let complete = zip(originals, outputs).allSatisfy { !$0.0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let status = complete && !combined.isEmpty && combined.allSatisfy { $0 == .underTranslated }
            ? "warning" : failures.applied.contains(where: { !$0.isEmpty }) || aggregate ? "blocked" : "pass"
        return Outcome(id: table.id, status: status, flags: failures.applied.map { $0.map { String(describing: $0) } }, aggregate: aggregate)
    }
}
let tables = try JSONDecoder().decode([Table].self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
let outcomes = tables.map { Quality().check($0) }
FileHandle.standardOutput.write(try JSONEncoder().encode(outcomes))
'''
    sf = work_dir / 'validator_replay.swift'
    bf = work_dir / 'validator_replay_bin'
    sf.write_text(swift_code)
    subprocess.run(
        ['swiftc', '-O', '-module-cache-path', '/tmp/swift-module-cache', str(sf), '-o', str(bf)],
        check=True,
    )
    return bf


def main():
    parser = argparse.ArgumentParser(description='TranslateHUD 真模型翻译效果回归脚本')
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument('--smoke', action='store_true', help='轻量抽测（RP-42 + 日常单位/保护项 + 德语严格防串语 + 流式保护项）')
    group.add_argument('--full', action='store_true', help='全量回归（黄金集 15 例 + 日常单位/流式 + 6 种非中文严格防串语）')
    args = parser.parse_args()

    mode_name = 'full' if args.full else 'smoke'
    ts = datetime.datetime.now().strftime('%Y%m%d-%H%M%S')
    out_dir = Path(tempfile.gettempdir()) / f'translatehud-regression-{mode_name}-{ts}'
    out_dir.mkdir(parents=True, exist_ok=True)

    endpoint, model, api_key = load_provider_config()
    cases = build_cases(args.full)
    jobs = [(c, m) for c in cases for m in c['modes']]
    print(f'开始 {mode_name} 回归：模型={model}，共 {len(jobs)} 次真实请求...', flush=True)

    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        records = list(pool.map(lambda jm: call_model(endpoint, model, api_key, jm[0], jm[1]), jobs))

    case_map = {c['id']: c for c in cases}
    validator_inputs = []
    report_items = []
    stats = {
        'totalCalls': len(records),
        'http200': 0,
        'batchJsonOk': 0,
        'batchTotal': 0,
        'streamLineOk': 0,
        'streamTotal': 0,
        'protectedOk': 0,
        'protectedTotal': 0,
        'semanticOk': 0,
        'semanticTotal': 0,
        'nonChineseLeakFree': 0,
        'nonChineseTotal': 0,
    }

    for rec in records:
        case = case_map[rec['caseId']]
        if rec['status'] == 200:
            stats['http200'] += 1
        item = {
            'id': rec['id'],
            'protocol': rec['protocol'],
            'language': rec['language'],
            'mode': rec['mode'],
            'status': rec['status'],
            'issues': [],
        }
        content = rec['content'] or ''
        if rec['protocol'] == 'batch':
            stats['batchTotal'] += 1
            n = len(case['cells'])
            outputs = None
            try:
                obj = json.loads(content)
                res = obj.get('results')
                if isinstance(res, list) and len(res) == n:
                    by_i = {it['i']: it['t'] for it in res if isinstance(it, dict) and set(it.keys()) == {'i', 't'}}
                    if set(by_i.keys()) == set(range(n)):
                        outputs = [by_i[i] for i in range(n)]
                        stats['batchJsonOk'] += 1
            except Exception as exc:
                item['issues'].append(f'JSON 解析失败: {exc}')
            if outputs is None:
                if not item['issues']:
                    item['issues'].append('JSON 索引或键名不完整')
            else:
                item['outputs'] = outputs
                for idx, tokens in case.get('protectedChecks', {}).items():
                    for tok in tokens:
                        stats['protectedTotal'] += 1
                        if tok in outputs[idx]:
                            stats['protectedOk'] += 1
                        else:
                            item['issues'].append(f'#{idx} 保护项丢失: {tok} => {outputs[idx]!r}')
                for idx, fn in case.get('semanticChecks', {}).items():
                    stats['semanticTotal'] += 1
                    if fn(outputs[idx]):
                        stats['semanticOk'] += 1
                    else:
                        item['issues'].append(f'#{idx} 语义未达标: {case["cells"][idx]["text"]!r} => {outputs[idx]!r}')
                if case.get('forbidChinese'):
                    stats['nonChineseTotal'] += 1
                    leaked = [i for i, t in enumerate(outputs) if HAN_RE.search(t)]
                    if not leaked:
                        stats['nonChineseLeakFree'] += 1
                    else:
                        item['issues'].append(f'非中文目标语泄漏中文字符: cells={leaked}')
                if case['language'] in ('Simplified Chinese (简体中文)', 'English'):
                    validator_inputs.append({
                        'id': rec['id'],
                        'isTable': case['isTable'],
                        'target': case['language'],
                        'pairs': [{'input': case['cells'][i]['text'], 'output': outputs[i]} for i in range(n)],
                    })
        else:
            stats['streamTotal'] += 1
            lines = content.splitlines()
            if len(lines) == case['lineCount']:
                stats['streamLineOk'] += 1
            else:
                item['issues'].append(f'行数不匹配: {len(lines)}/{case["lineCount"]}')
            item['lineCount'] = len(lines)
            for tok in case.get('protectedTokens', []):
                stats['protectedTotal'] += 1
                if tok in content:
                    stats['protectedOk'] += 1
                else:
                    item['issues'].append(f'流式保护项丢失: {tok}')
            if case.get('forbidChinese'):
                stats['nonChineseTotal'] += 1
                if not HAN_RE.search(content):
                    stats['nonChineseLeakFree'] += 1
                else:
                    item['issues'].append('流式非中文目标语泄漏中文字符')
        report_items.append(item)

    # Run repo's real Swift TranslationValidator replay
    val_outcomes = {}
    if validator_inputs:
        val_bin = build_validator_binary(out_dir)
        val_in = out_dir / 'validator-input.json'
        val_in.write_text(json.dumps(validator_inputs, ensure_ascii=False, indent=2) + '\n')
        raw_out = subprocess.check_output([str(val_bin), str(val_in)], text=True)
        for o in json.loads(raw_out):
            val_outcomes[o['id']] = o

    val_pass = val_warn = val_blk = 0
    for item in report_items:
        o = val_outcomes.get(item['id'])
        if o:
            item['validator'] = o['status']
            if o['status'] == 'pass':
                val_pass += 1
            elif o['status'] == 'warning':
                val_warn += 1
                flagged = [(i, f) for i, f in enumerate(o['flags']) if f]
                item['validatorFlagged'] = flagged
            else:
                val_blk += 1
                flagged = [(i, f) for i, f in enumerate(o['flags']) if f]
                item['validatorFlagged'] = flagged
                item['issues'].append(f'客户端校验器拦截: {flagged}')

    summary = {
        'mode': mode_name,
        'model': model,
        'timestamp': ts,
        'stats': stats,
        'validatorSummary': {'pass': val_pass, 'warning': val_warn, 'blocked': val_blk, 'total': len(val_outcomes)},
        'items': report_items,
    }
    summary_path = out_dir / 'summary.json'
    summary_path.write_text(json.dumps(summary, ensure_ascii=False, indent=2) + '\n')

    print('\n=== 回归统计汇总 ===')
    print(f"HTTP 200          : {stats['http200']}/{stats['totalCalls']}")
    print(f"Batch JSON/索引   : {stats['batchJsonOk']}/{stats['batchTotal']}")
    if stats['streamTotal']:
        print(f"Stream 行数对齐   : {stats['streamLineOk']}/{stats['streamTotal']}")
    print(f"保护项逐字符保留  : {stats['protectedOk']}/{stats['protectedTotal']}")
    if stats['semanticTotal']:
        print(f"语义专项核对      : {stats['semanticOk']}/{stats['semanticTotal']}")
    if stats['nonChineseTotal']:
        print(f"非中文严格防串语  : {stats['nonChineseLeakFree']}/{stats['nonChineseTotal']}")
    print(f"客户端校验器回放  : pass={val_pass} warning={val_warn} blocked={val_blk} / {len(val_outcomes)}")
    print(f"完整记录已保存至  : {summary_path}")

    failed_items = [it for it in report_items if it['issues']]
    if failed_items:
        print('\n--- 发现未达标项 ---')
        for it in failed_items:
            print(f"  {it['id']}: {it['issues']}")
        sys.exit(1)
    print('\n全部红线项通过！')


if __name__ == '__main__':
    main()
