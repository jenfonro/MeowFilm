# Windows 原生音质与空间策略

## 职责边界

自动与手动入口的共同边界见[歌曲资料与智能播放](../common/music/smart-playback.md#自动与手动选择)。

- 音质策略由原生 `MusicPreferencesService` 唯一持有，设置页、官方播放链和洛雪音源播放链只消费该 owner。
- 设置页修改后立即保存并立即生效，不维护页面草稿、保存按钮、放弃按钮或重新读取按钮。
- 音质策略不代表解码器、声卡或输出设备已经验证对应格式；结果中的验证字段必须保持真实。
- 当前产品没有下载管理入口或 `music.online.download` 协议。缓存、播放许可和用户下载保持不同职责。

## 当前持久格式

- 存储：App 共享永久库中的类型化音质关系；以下 JSON 仅表达领域记录字段。
- 区域：`native-quality-policy`。
- 当前且唯一格式：

```json
{
  "schema": 1,
  "revision": 0,
  "request": "flac",
  "qualityOrder": ["master", "spatial", "enhanced", "hires", "lossless", "high", "standard"],
  "qualityEnabled": ["master", "spatial", "enhanced", "hires", "lossless", "high", "standard"],
  "spatialOrder": ["dolby", "dts_x", "sony360", "sky", "vivid", "qq_atmos", "viper_atmos"],
  "spatialEnabled": ["dolby", "dts_x", "sony360", "sky", "vivid", "qq_atmos", "viper_atmos"]
}
```

- 全新数据库尚未写入该区域时，owner 返回上述当前默认值，不产生写入。
- 已存在的区域按当前消费字段读取；排序可只包含部分档位，未排序档位排在已排序档位之后，读取不补写。实际字段类型错误、必需字段缺失、重复项或未知项明确失败，不修复、不重写；设置页补足可选项只影响展示。
- 当前格式只接受 `auto`、`128k`、`192k`、`320k`、`flac`、`flac24bit`、`master` 请求。
- 启用集合可为空；空间类别启用但空间子类为空同样保留原值。自动播放没有可用档位时返回 `QUALITY_DISABLED`，读取和保存不静默重新启用档位。

## 异步服务接口

`MusicPreferencesService.GetQualityPolicyAsync` 返回 `MusicQualitySettingsResult`，包含当前策略及其稳定签名。`SaveQualityPolicyAsync` 接受当前 `ifRevision`、请求音质、质量及空间类别的顺序与启用集合，成功后发布 `QualityPolicyChanged`。

保存在共享永久库的类型化音质关系及 revision 上执行 CAS，校验实际消费字段；音质与歌词、脚本及其它偏好分别保存。写入结果不确定时调用方读取当前权威结果，不重放原 CAS；不一致时恢复权威展示并报告失败。

## 播放选择

自动播放从首选档起沿 qualityOrder 向后跳禁用项，每档穷尽官方与脚本、缓存优先，再降级；auto 从首档开始。
同一请求对应的缓存若经解码证实为排序更高的已启用音质，自动播放可以直接复用并展示实际音质；低档缓存不能提前跳过高档，手动换档仍须命中指定档位。
已有录音缺少 types 且未声明 qualityKnown:true，可向声明该音质的脚本明确取链；明确反证则不派发。
`music.online.resolve` 本身只取一个具体音质，不执行自动回退。播放器手动换档不改设置、不降级，准备成功后才交接。
来源页使用独立手动策略投影，包含启用脚本全部兼容音质；明确选择及其精确续链不再套用自动禁用档位。自动播放仍读取持久策略。策略变更停止后续旧策略派发，已在途短解析自然完成；发布及交接使用当前策略签名，不重启已打开媒体。完整行为见[统一选源](music-official-selection.md)。
