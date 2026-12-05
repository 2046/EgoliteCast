# protocol

三端共享的契约。改动这里等于同时改 capture（Swift）、relay（Go）、viewer（JS）。

## 三个面

| 面 | 传输 | 格式 | 说明 |
|---|---|---|---|
| capture → relay | 本地 Unix socket | 二进制帧 + JSON 头 | H.264 Annex B |
| viewer ↔ relay | 同 origin WebSocket | JSON | 信令、输入、状态 |
| relay 内部 | 文件 | JSON | 会话注册表，schema 见 `session.schema.json` |

## 帧封装

```
+--------+----------+--------------+------------------+
| 总长:u32| 头长:u32 | header:JSON  | payload: bytes   |
+--------+----------+--------------+------------------+
```

`len` 是大端，指 header + payload 的总长度。

## 采集连接的第一帧是 hello

连上 socket 后先发一帧，payload 为空，relay 用它把连接绑定到会话：

```json
{ "v": 0, "kind": "hello", "session": "me", "account": "me" }
```

之后才是视频帧。

## 帧头字段header 字段：

```json
{ "seq": 1, "ptsUs": 0, "key": true, "codec": "h264", "w": 1788, "h": 1200 }
```

`ptsUs` 必须取编码包自己的 PTS，不是送入帧的 PTS——VideoToolbox 会延迟输出，
用错时间戳会导致播放端抖动。这是 MVP 已经踩过的坑。

## 版本

顶层 `v` 字段。`v=0` 期间只做加法（新增可选字段）；删改字段或改语义就升 `v`。
三端必须拒绝自己不认识的主版本，不要尝试兼容。

## 原则

- 坐标一律归一化到 `[0,1]`，与会话分辨率解耦。
- 输入事件带单调递增 `seq`，接收端丢弃乱序和重复。
- 状态机的权威在 relay，viewer 只渲染，不自行推断谁在控制。
