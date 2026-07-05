## 1. 架构设计

```mermaid
flowchart TB
    subgraph "前端层"
        A["React + TypeScript + Vite"]
        B["Tailwind CSS"]
        C["Zustand 状态管理"]
    end
    subgraph "数字人引擎层"
        D["魔珐星云 JS SDK<br/>xmovAvatar"]
        E["端侧3D渲染引擎<br/>WebGL"]
        F["TTS + 表情/骨骼参数流"]
    end
    subgraph "业务数据层"
        G["博物馆讲解词数据"]
        H["展品信息数据"]
        I["讲解状态管理"]
    end
    A --> D
    A --> C
    C --> I
    I --> D
    D --> E
    D --> F
    A --> B
    I --> G
    I --> H
```

## 2. 技术说明

- **前端框架**: React@18 + TypeScript + Vite
- **样式方案**: Tailwind CSS@3
- **状态管理**: Zustand
- **数字人引擎**: 魔珐星云 JS SDK (xmovAvatar) - 通过CDN加载
- **图标库**: lucide-react
- **后端**: 无（纯前端应用，数字人API通过魔珐星云云端服务）
- **数据**: 前端内置Mock数据（博物馆讲解词和展品信息）

### 数字人SDK集成方案

魔珐星云提供端侧渲染SDK，核心特性：
1. **端侧渲染**: 3D数字人在浏览器端通过WebGL实时渲染，无需云端推流
2. **参数流驱动**: 云端下发表情/骨骼参数（KB级），而非视频流（MB级）
3. **流式TTS**: 支持流式文本转语音，首字延迟≤500ms
4. **自然表情动作**: 基于语义生成表情权重、骨骼旋转、动作意图
5. **随时打断**: 支持实时打断当前播报

SDK核心API：
- `new XmovAvatar({containerId, appId, appSecret, gatewayServer, ...})` - 创建实例
- `avatar.init({onDownloadProgress, onError, onClose})` - 初始化加载资源
- `avatar.speak(text, isStart, isEnd)` - 驱动数字人说话
- `avatar.idle()` / `avatar.interactiveidle()` - 切换待机状态
- `avatar.destroy()` - 销毁实例释放资源

## 3. 路由定义

| 路由 | 用途 |
|------|------|
| `/` | 展品选择页（首页） |
| `/guide/:exhibitId` | 讲解主页（数字人讲解指定展品） |

## 4. 数据模型

### 4.1 展品数据

```typescript
interface Exhibit {
  id: string;
  name: string;
  dynasty: string;
  category: string;
  imageUrl: string;
  briefDescription: string;
  guideScript: GuideSection[];
}

interface GuideSection {
  content: string;
  emotion: 'calm' | 'storytelling' | 'serious';
  gesture: 'nod' | 'hand-raise' | 'point' | 'none';
}
```

### 4.2 讲解状态

```typescript
interface GuideState {
  currentExhibit: Exhibit | null;
  currentSectionIndex: number;
  isPlaying: boolean;
  isPaused: boolean;
  avatarReady: boolean;
  sdkLoading: boolean;
  loadingProgress: number;
  subtitle: string;
  emotion: 'calm' | 'storytelling' | 'serious';
}
```
