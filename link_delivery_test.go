package main

import (
	"encoding/base64"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestLinkDeliveryStream(t *testing.T) {
	for _, reply := range []string{"posted\ncontinue\n", "failed\n"} {
		var out strings.Builder
		post, checkpoint := deliveryStream(strings.NewReader(reply), &out)
		payload := "https://example.com/article/" + "\n"
		err := post("article-id", "link\n"+payload)
		if (err != nil) != (reply == "failed\n") {
			t.Fatal("リンク投稿の応答が不正", err)
		}
		if err == nil {
			if err := checkpoint(); err != nil {
				t.Fatal(err)
			}
		}
		want := "link article-id " + base64.StdEncoding.EncodeToString([]byte(payload)) + "\n"
		if !strings.HasPrefix(out.String(), want) {
			t.Fatalf("unexpected event: %q", out.String())
		}
	}
}

func TestShellLinkPayload(t *testing.T) {
	script, err := os.ReadFile("scripts/run.sh")
	if err != nil {
		t.Fatal(err)
	}
	start := strings.Index(string(script), "post_article() {")
	end := strings.Index(string(script)[start:], "\nwhile IFS=") + start
	for _, fail := range []bool{false, true} {
		t.Run(fmt.Sprint(fail), func(t *testing.T) {
			dir := t.TempDir()
			mock := "#!/usr/bin/env bash\nprintf '%s\\n' \"$@\" > \"$TEST_ARGS\"\ncat > \"$TEST_BODY\"\n"
			if fail {
				mock += "exit 1\n"
			}
			if err := os.WriteFile(filepath.Join(dir, "notify_slack"), []byte(mock), 0700); err != nil {
				t.Fatal(err)
			}
			payload := "https://example.com/article/" + "\n"
			cmd := exec.Command("bash", "-c", "set -euo pipefail\n"+string(script)[start:end]+"\npost_article")
			cmd.Env = append(os.Environ(), "PATH="+dir+":"+os.Getenv("PATH"), "event=link test", "id=test", "link_payload="+base64.StdEncoding.EncodeToString([]byte(payload)), "TEST_ARGS="+filepath.Join(dir, "args"), "TEST_BODY="+filepath.Join(dir, "body"))
			if b, err := cmd.CombinedOutput(); (err != nil) != fail {
				t.Fatalf("投稿結果が不正: %s %v", b, err)
			}
			body, err := os.ReadFile(filepath.Join(dir, "body"))
			if err != nil || string(body) != payload {
				t.Fatal("リンク本文が不正", string(body), err)
			}
			args, err := os.ReadFile(filepath.Join(dir, "args"))
			if err != nil || !strings.Contains(string(args), "-snippet-type\ntext\n-filename\ntest.txt") {
				t.Fatal("プレーンテキスト投稿ではありません", string(args), err)
			}
		})
	}
}

func TestShellMessagePost(t *testing.T) {
	script, err := os.ReadFile("scripts/run.sh")
	if err != nil {
		t.Fatal(err)
	}
	start := strings.Index(string(script), "post_article() {")
	end := strings.Index(string(script)[start:], "\nwhile IFS=") + start
	for _, tc := range []struct {
		name, response string
		fail           bool
	}{{"ok", `{"ok":true,"ts":"1.2"}`, false}, {"error", `{"ok":false,"error":"missing_scope"}`, true}} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			if err := os.MkdirAll(filepath.Join(dir, "output", "pending"), 0700); err != nil {
				t.Fatal(err)
			}
			md := "# 記事のタイトル\n\n原文URL: https://example.com/a\n\n情報源: 例\nscore: 1.5\n\nひとこと: 要点の1文\n\n- 要点\n\n**用語集**\n- WAL（Write-Ahead Log）: 意味\n"
			if err := os.WriteFile(filepath.Join(dir, "output", "pending", "test.md"), []byte(md), 0600); err != nil {
				t.Fatal(err)
			}
			mock := "#!/usr/bin/env bash\nprintf '%s\\n' \"$@\" > \"$TEST_ARGS\"\n{ cat; echo; } >> \"$TEST_BODY\"\necho '" + tc.response + "'\n"
			if err := os.WriteFile(filepath.Join(dir, "curl"), []byte(mock), 0700); err != nil {
				t.Fatal(err)
			}
			cmd := exec.Command("bash", "-c", "set -euo pipefail\n"+string(script)[start:end]+"\npost_article")
			cmd.Env = append(os.Environ(), "PATH="+dir+":"+os.Getenv("PATH"), "SLACK_POST_MODE=message", "event=ready test", "id=test",
				"work="+dir, "output="+filepath.Join(dir, "output"), "NOTIFY_SLACK_TOKEN=SECRET_TOKEN", "NOTIFY_SLACK_CHANNEL_ID=C1",
				"TEST_ARGS="+filepath.Join(dir, "args"), "TEST_BODY="+filepath.Join(dir, "body"))
			out, err := cmd.CombinedOutput()
			if (err != nil) != tc.fail {
				t.Fatalf("投稿結果が不正: %s %v", out, err)
			}
			if tc.fail && !strings.Contains(string(out), "missing_scope") {
				t.Fatal("エラーコードが出力されていません", string(out))
			}
			args, _ := os.ReadFile(filepath.Join(dir, "args"))
			if strings.Contains(string(args)+string(out), "SECRET_TOKEN") {
				t.Fatal("トークンが引数か出力に含まれています")
			}
			if _, err := os.Stat(filepath.Join(dir, "slack-header")); !os.IsNotExist(err) {
				t.Fatal("トークンのヘッダーファイルが残っています")
			}
			body, _ := os.ReadFile(filepath.Join(dir, "body"))
			var posts []string
			for _, line := range strings.Split(string(body), "\n") {
				if line != "" {
					posts = append(posts, line)
				}
			}
			surface := "**[記事のタイトル](https://example.com/a)**\n例 ・ score 1.5\n\nひとこと: 要点の1文"
			if !strings.Contains(posts[0], `"type":"markdown"`) || !strings.Contains(posts[0], strings.ReplaceAll(surface, "\n", `\n`)) || strings.Contains(posts[0], "要点\\n") || !strings.Contains(posts[0], `"unfurl_links":false`) {
				t.Fatal("表面の投稿本文が不正", posts[0])
			}
			if tc.fail {
				if len(posts) != 1 {
					t.Fatal("失敗したのにスレッドへ投稿しています", string(body))
				}
				return
			}
			thread := "- 要点\n\n**用語集**\n- WAL（Write-Ahead Log）: 意味"
			if len(posts) != 2 || !strings.Contains(posts[1], `"thread_ts":"1.2"`) || !strings.Contains(posts[1], strings.ReplaceAll(thread, "\n", `\n`)) {
				t.Fatal("スレッドの投稿本文が不正", string(body))
			}
		})
	}
}
