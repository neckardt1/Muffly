import assert from "node:assert/strict";
import { checkSuiteNavigation, phones } from "../mobile-layout.mjs";
import { resetRound, startButton } from "../hosted-worker.mjs";

export default async function guidedHome(worker) {
  const {page,origin}=worker;
  await resetRound(worker);
  await page.goto(origin);
  const practice=page.getByRole("link",{name:"Habit practice",exact:true});
  // The synthetic account has no agent-prepared plan; manual access is available.
  await page.getByText("No plan prepared yet.").waitFor();
  for(const size of phones) {
    await page.setViewportSize(size);
    await checkSuiteNavigation(page);
    assert(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth));
  }
  await practice.click();
  await startButton(page).click();
  await page.getByRole("button",{name:"Reveal answer",exact:true}).click();
  await page.getByText("Fixture answer",{exact:true}).waitFor();
  await page.getByRole("link",{name:"Home",exact:true}).click();
  const resume=page.getByRole("link",{name:/^Resume practice/});
  await resume.waitFor();
  await resume.click();
  await page.getByText("Fixture answer",{exact:true}).waitFor();
  await page.getByRole("link",{name:"Home",exact:true}).click();
  const skip=page.getByRole("button",{name:"Skip today",exact:true});
  const saved=page.waitForResponse(r=>r.url().endsWith("/rpc/daily_practice_skip")&&r.request().method()==="POST");
  await skip.click();
  assert((await saved).ok());
  await page.reload();
  await page.getByText("No plan prepared yet.").waitFor();
  assert.equal(await resume.count(),0);
  await page.getByRole("link",{name:"Habits",exact:true}).last().click();
  await page.getByRole("button",{name:"Resume set",exact:true}).waitFor();
}
