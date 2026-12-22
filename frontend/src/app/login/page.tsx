import type { Metadata } from "next";
import { Suspense } from "react";

import { LoginView } from "@/app/login/LoginView";

export const metadata: Metadata = { title: "ログイン" };

// 動いている版（コミットの先頭 12 文字）。この画面はビルド時に HTML になるため、ビルドしたときの値が入る。
// イメージのビルドで渡し（frontend/Dockerfile の VERSION）、ローカルの next dev では dev になる
const version = process.env.APP_VERSION || "dev";

// useSearchParams を使う Client Component は Suspense で囲む（囲まないとビルドで失敗する）。
// 囲んだ中身は静的な HTML に入らない。版は外に置き、デプロイ後の疎通確認（scripts/smoke-test.sh）が
// HTML だけで読めるようにする。1 つの文字列で書くのは、React が文字と値の間にコメントを挟まないようにするため
export default function LoginPage() {
  return (
    <div className="flex min-h-dvh flex-col">
      <Suspense>
        <LoginView />
      </Suspense>
      <footer className="mt-auto px-4 pb-4 text-center text-xs text-muted">{`バージョン: ${version}`}</footer>
    </div>
  );
}
