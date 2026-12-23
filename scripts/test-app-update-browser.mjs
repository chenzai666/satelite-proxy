import assert from "node:assert/strict";
import { pathToFileURL } from "node:url";

if (process.env.CI !== "true") throw new Error("此浏览器测试仅允许在 CI 运行");
if (!process.env.PLAYWRIGHT_MODULE) throw new Error("缺少 PLAYWRIGHT_MODULE");
const { chromium } = await import(pathToFileURL(process.env.PLAYWRIGHT_MODULE).href);
const browser = await chromium.launch({ headless: true });
const releaseUrl = "https://github.com/chenzai666/satelite-proxy/releases/latest";
const fixtureUrl = "http://127.0.0.1:1440/scripts/ui-smoke/core-selection.html?mode=app-update";

try {
  const page = await browser.newPage({ viewport: { width: 1280, height: 900 } });
  const errors = [];
  page.on("pageerror", error => errors.push(error.message));

  async function openVersionTab() {
    await page.getByRole("button", { name: "版本", exact: true }).click();
    await page.locator(".app-card").waitFor();
  }

  const appCard = page.locator(".app-card");
  const update = appCard.getByRole("button", { name: "一键更新", exact: true });
  const check = appCard.getByRole("button", { name: "检测更新", exact: true });
  const releases = appCard.getByRole("button", { name: "前往发布页", exact: true });
  const kernelChecks = page.locator(".kernel-list").getByRole("button", { name: "检测更新", exact: true });

  await page.goto(fixtureUrl);
  await openVersionTab();
  await update.waitFor();
  assert.deepEqual(await page.evaluate(() => window.coreFixture.appUpdate.checks), [{ force: false }]);
  await check.click();
  await update.click();
  assert.deepEqual(await page.evaluate(() => window.coreFixture.appUpdate.checks), [{ force: false }, { force: true }]);
  const confirmation = await page.evaluate(() => window.coreFixture.appUpdate.confirmations.at(-1));
  assert.match(confirmation.message, /1\.0\.51.*退出并重启.*代理连接会中断/);
  assert.equal(confirmation.kind, "warning");
  assert.deepEqual(await page.evaluate(() => window.coreFixture.appUpdate.installs), []);

  await page.evaluate(() => { window.coreFixture.appUpdate.dialogReply = "Ok"; });
  await update.click();
  await appCard.getByRole("status").getByText("正在下载并准备更新…").waitFor();
  assert.deepEqual(await page.evaluate(() => window.coreFixture.appUpdate.installs), [{ version: "1.0.51" }]);
  assert.equal(await update.isDisabled(), true);
  assert.equal(await check.isDisabled(), true);
  assert.equal(await releases.isEnabled(), true);
  await page.evaluate(() => window.coreFixture.appProgress("downloading", 42));
  await appCard.getByRole("status").getByText("42%", { exact: true }).waitFor();
  assert.equal(await page.locator(".core-download-toast").count(), 0, "应用更新进度只显示在应用卡");
  assert.equal(await kernelChecks.count(), 3);
  for (const button of await kernelChecks.all()) assert.equal(await button.isEnabled(), true);
  await page.evaluate(() => window.coreFixture.appProgress("verifying", 100));
  await appCard.getByRole("status").getByText("正在校验更新包…").waitFor();
  assert.equal(await appCard.getByText("100%", { exact: true }).count(), 0);

  await page.getByRole("button", { name: "重新进入设置", exact: true }).click();
  await openVersionTab();
  await appCard.getByRole("status").getByText("正在下载并准备更新…").waitFor();
  assert.equal(await update.isDisabled(), true);
  assert.equal(await page.evaluate(() => window.coreFixture.appUpdate.installs.length), 1);
  await page.evaluate(() => window.coreFixture.appUpdate.finish(false));
  const errorDialog = appCard.getByRole("dialog");
  await errorDialog.getByText(/未能准备 Satelite 更新/).waitFor();
  assert.doesNotMatch(await errorDialog.innerText(), /internal updater diagnostic/);
  await errorDialog.getByRole("button", { name: "前往发布页", exact: true }).click();
  assert.deepEqual(await page.evaluate(() => window.coreFixture.appUpdate.releases), [releaseUrl]);
  await check.click();
  await update.click();
  await page.waitForFunction(() => window.coreFixture.appUpdate.installs.length === 2);
  await page.evaluate(() => window.coreFixture.appUpdate.finish(true));
  await appCard.getByRole("status").getByText("更新已准备就绪，Satelite 正在重启…").waitFor();
  assert.equal(await update.isDisabled(), true);

  for (const params of [
    "&platform=linux-amd64",
    "&platform=darwin-arm64",
    "&platform=windows-arm64",
    "&latest=1.0.51-rc.1",
    "&latest=1.0.50&available=false",
  ]) {
    await page.goto(fixtureUrl + params);
    await openVersionTab();
    await appCard.locator(".ver-stat .pill").waitFor();
    assert.equal(await update.count(), 0, params);
    await check.click();
    await releases.click();
    assert.deepEqual(await page.evaluate(() => window.coreFixture.appUpdate.checks), [{ force: false }, { force: true }]);
    assert.deepEqual(await page.evaluate(() => window.coreFixture.appUpdate.releases), [releaseUrl]);
    assert.deepEqual(await page.evaluate(() => window.coreFixture.appUpdate.installs), []);
    assert.deepEqual(await page.evaluate(() => window.coreFixture.unexpected), []);
  }
  assert.deepEqual(errors, []);
} finally {
  await browser.close();
}
