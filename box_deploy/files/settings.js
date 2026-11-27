// Node-RED 最小配置：固定流程文件名，保证预置 flow.json 被加载
// 端口/编辑器根与 config.env、README 3.5 访问表保持一致（8080 面板由 ecr-collector 独立提供）
module.exports = {
    uiPort: 1880,
    flowFile: 'flows.json',
    httpAdminRoot: '/',
    httpNodeRoot: '/api',
    userDir: '/root/.node-red/',
    functionGlobalContext: {},
    logging: {
        console: { level: 'info', metrics: false, audit: false }
    },
    editorTheme: {
        projects: { enabled: false }
    }
    // 安全说明：当前未启用 adminAuth，编辑器对局域网免密开放，
    // 目的是满足交接单「鼠标可进后台改逻辑」，现场用 HDMI + USB 鼠标直接改流程。
    // 若盒子会暴露在不受信任的网络，按需打开下面配置（密码用 bcrypt 哈希）：
    // adminAuth: { type: "credentials", users: [{
    //     username: "admin", password: "<bcrypt hash>", permissions: "*"
    // }] },
};
