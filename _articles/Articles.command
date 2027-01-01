#!/usr/bin/env python3
"""Write and publish articles on sanderowen.com.

Double-click this file, or run it in Terminal:
    ./Articles.command new "My title"
    ./Articles.command publish

Articles are the .md files in this folder. One that is committed to git is
published; one that isn't is a draft. The pages in ../articles are generated
from them, so edit the .md files and not those pages.
"""
import datetime
import html
import re
import shutil
import subprocess
import sys
import tempfile
import unicodedata
from email.utils import format_datetime
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
SITE = "https://www.sanderowen.com"
LIVE_BRANCH = "master"


class Problem(Exception):
    """Something to tell the user, without a traceback."""


def git(*args, check=True):
    result = subprocess.run(["git", *args], cwd=str(ROOT), stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, encoding="utf-8")
    if check and result.returncode:
        raise Problem("Git said:\n" + (result.stderr or result.stdout).strip())
    return result.stdout


def ask(question, default_yes=False):
    answer = input(question + (" [Y/n] " if default_yes else " [y/N] ")).strip().lower()
    return answer in ("y", "yes") or (default_yes and not answer)


# ---------- Text to HTML ----------

def inline(text, images):
    kept = []

    def keep(markup):
        kept.append(markup)
        return "\x00%d\x00" % (len(kept) - 1)

    def image(m):
        src = m.group(2)
        if not re.match(r"https?://", src):
            src = src.split("/")[-1]
            images.add(src)
            src = "../images/" + src
        return keep('<img src="%s" alt="%s">' % (html.escape(src), html.escape(m.group(1))))

    def link(m):
        return keep('<a href="%s">' % html.escape(m.group(2))) + m.group(1) + keep("</a>")

    def bare(m):
        url = m.group(0)
        tail = re.search(r"[.,;:!?)]*$", url).group(0)
        url = url[:len(url) - len(tail)]
        return keep('<a href="%s">%s</a>' % (html.escape(url), html.escape(url))) + tail

    text = re.sub(r"`([^`]+)`", lambda m: keep("<code>%s</code>" % html.escape(m.group(1))), text)
    text = re.sub(r"!\[([^\]]*)\]\(([^)]+)\)", image, text)
    text = re.sub(r"\[([^\]]+)\]\(([^)\s]+)\)", link, text)
    text = re.sub(r"https?://[^\s<>\x00]+", bare, text)
    text = html.escape(text, quote=False)
    text = re.sub(r"\*\*(\S(?:.*?\S)?)\*\*", r"<strong>\1</strong>", text)
    text = re.sub(r"\*(\S(?:.*?\S)?)\*", r"<em>\1</em>", text)
    text = re.sub(r"(?<!\w)_(\S(?:.*?\S)?)_(?!\w)", r"<em>\1</em>", text)
    # Curly quotes and long dashes, as on the rest of the site
    text = re.sub(r'(^|[\s(\[>\u2014])"', "\\1\u201c", text).replace('"', "\u201d")
    text = re.sub(r"(^|[\s(\[>\u2014\u201c])'", "\\1\u2018", text).replace("'", "\u2019")
    text = text.replace("---", "\u2014").replace("--", "\u2014")
    return re.sub("\x00(\\d+)\x00", lambda m: kept[int(m.group(1))], text)


YOUTUBE = re.compile(r"https?://(?:www\.|m\.)?(?:youtube\.com/(?:watch\?(?:\S*&)?v=|shorts/|live/)"
                     r"|youtu\.be/)([\w-]{11})\S*$")
STARTS = {"ul": re.compile(r"[-*\u2022]\s+"), "ol": re.compile(r"\d+[.)]\s+"),
          "quote": re.compile(r">\s?")}


def to_html(text, images):
    out, kind, lines = [], None, []

    def flush():
        nonlocal kind, lines
        lines = [l for l in lines if l]
        if kind == "p":
            content = inline(" ".join(lines), images)
            if re.fullmatch(r"<img [^>]*>", content):
                caption = re.search(r'alt="([^"]*)"', content).group(1)
                content = "<figure>%s%s</figure>" % (
                    content, "<figcaption>%s</figcaption>" % caption if caption else "")
                out.append(content)
            else:
                out.append("<p>%s</p>" % content)
        elif kind == "quote":
            out.append("<blockquote>%s</blockquote>" % inline(" ".join(lines), images))
        elif kind:
            items = "\n".join("<li>%s</li>" % inline(line, images) for line in lines)
            out.append("<%s>\n%s\n</%s>" % (kind, items, kind))
        kind, lines = None, []

    for line in text.splitlines():
        line = line.strip()
        heading = re.match(r"(#{1,6})\s+(.+?)\s*#*$", line)
        video = YOUTUBE.match(line)
        start = next((k for k, pattern in STARTS.items() if pattern.match(line)), None)
        if not line:
            # A blank line between list items doesn't start a new list
            if kind not in ("ul", "ol"):
                flush()
            else:
                lines.append("")
        elif heading:
            flush()
            tag = "h2" if len(heading.group(1)) < 3 else "h3"
            out.append("<%s>%s</%s>" % (tag, inline(heading.group(2), images), tag))
        elif video:
            flush()
            out.append('<p class="article-video"><iframe src="https://www.youtube.com/embed/%s?rel=0" '
                       'title="YouTube video player" frameborder="0" allow="encrypted-media; '
                       'picture-in-picture; web-share" allowfullscreen></iframe></p>' % video.group(1))
        elif start:
            if kind != start:
                flush()
            kind = start
            lines.append(STARTS[start].sub("", line, 1))
        elif kind in ("ul", "ol") and lines[-1]:
            lines[-1] += " " + line
        else:
            if kind in ("ul", "ol"):
                flush()
            kind = kind or "p"
            lines.append(line)
    flush()
    return "\n\n".join(out)


# ---------- Articles ----------

class Article:
    def __init__(self, name, text):
        self.slug = name[:-3]
        fields = {}
        lines = text.lstrip("\ufeff").splitlines()
        while lines:
            m = re.match(r"\s*(title|date|summary)\s*:(.*)", lines[0], re.I)
            if m:
                fields[m.group(1).lower()] = m.group(2).strip()
            elif lines[0].strip():
                break
            lines.pop(0)
        self.title = fields.get("title", "")
        self.summary = fields.get("summary", "")
        self.images = set()
        self.body = to_html("\n".join(lines), self.images)
        if not self.title:
            raise Problem("%s has no title. Add a line at the top: Title: ..." % name)
        try:
            self.date = datetime.datetime.strptime(fields.get("date", ""), "%Y-%m-%d").date()
        except ValueError:
            raise Problem("%s needs a date at the top, like this: Date: %s"
                          % (name, datetime.date.today()))
        if not self.body:
            raise Problem("%s has no text yet." % name)
        for image in sorted(self.images):
            if not (ROOT / "images" / image).is_file():
                raise Problem('%s uses the picture "%s", but it isn\'t in the images folder.' % (name, image))

    def heading(self):
        return inline(self.title, set())

    def day(self):
        return "%s %d, %d" % (self.date.strftime("%B"), self.date.day, self.date.year)


def page(title, description, content):
    template = (HERE / "template.html").read_text(encoding="utf-8")
    values = {"TITLE": html.escape(title), "DESCRIPTION": html.escape(description), "CONTENT": content}
    return re.sub(r"\{\{(\w+)\}\}", lambda m: values[m.group(1)], template)


def build(articles, folder):
    """Write the article pages, the list and the feed. Returns the files written."""
    folder.mkdir(exist_ok=True)
    articles = sorted(articles, key=lambda a: (a.date, a.slug), reverse=True)
    files = {}
    for i, a in enumerate(articles):
        links = ""
        if i + 1 < len(articles):
            older = articles[i + 1]
            links += '<a class="link" href="%s.html">&larr; %s</a>\n' % (older.slug, older.heading())
        if i:
            newer = articles[i - 1]
            links += '<a class="link newer" href="%s.html">%s &rarr;</a>\n' % (newer.slug, newer.heading())
        nav = '\n<div class="article-nav">\n%s</div>' % links if links else ""
        files[a.slug + ".html"] = page("Sander Owen \u2013 " + a.title, a.summary or a.title, (
            '<article class="article">\n<h1>%s</h1>\n<p class="article-date">%s</p>\n'
            '<div class="article-body">\n%s\n</div>%s\n</article>') % (a.heading(), a.day(), a.body, nav))

    items = "\n".join(
        '<div class="article-item">\n<h2><a class="current" href="%s.html">%s</a></h2>\n'
        '<p class="article-date">%s</p>%s\n</div>' % (
            a.slug, a.heading(), a.day(),
            "\n<p>%s</p>" % inline(a.summary, set()) if a.summary else "") for a in articles)
    files["index.html"] = page("Sander Owen \u2013 Articles", "Articles by Sander Owen.",
                               '<div class="article-list">\n<h1>Articles</h1>\n%s\n</div>'
                               % (items or "<p>The first article is on its way.</p>"))

    entries = ""
    for a in articles:
        url = "%s/articles/%s.html" % (SITE, a.slug)
        when = datetime.datetime.combine(a.date, datetime.time(12), datetime.timezone.utc)
        body = a.body.replace('src="../', 'src="%s/' % SITE)
        entries += ("<item>\n<title>%s</title>\n<link>%s</link>\n<guid>%s</guid>\n<pubDate>%s</pubDate>\n"
                    "<description>%s</description>\n</item>\n") % (
            html.escape(a.title), url, url, format_datetime(when), html.escape(body))
    files["feed.xml"] = ('<?xml version="1.0" encoding="UTF-8"?>\n<rss version="2.0">\n<channel>\n'
                         "<title>Sander Owen: Articles</title>\n<link>%s/articles/</link>\n"
                         "<description>Articles by Sander Owen.</description>\n%s</channel>\n</rss>\n"
                         % (SITE, entries))
    for name, text in files.items():
        (folder / name).write_text(text, encoding="utf-8")
    return ["articles/" + name for name in files]


def published():
    """File name -> text, as last published."""
    names = git("ls-tree", "--name-only", "HEAD", "_articles/").splitlines()
    return {n.split("/")[-1]: git("show", "HEAD:" + n) for n in names if n.endswith(".md")}


# ---------- Commands ----------

def new(title):
    title = title.strip() or input("Title of the new article: ").strip()
    if not title:
        raise Problem("No title, so nothing was created.")
    plain = title.lower()
    for letter, ascii_ in (("\u00e6", "ae"), ("\u00f8", "o"), ("\u00e5", "a"), ("'", ""), ("\u2019", "")):
        plain = plain.replace(letter, ascii_)
    plain = unicodedata.normalize("NFKD", plain).encode("ascii", "ignore").decode()
    slug = re.sub(r"[^a-z0-9]+", "-", plain).strip("-")
    if not slug or slug == "index":
        raise Problem("Please use a different title, with some ordinary letters in it.")
    path = HERE / (slug + ".md")
    if path.exists():
        raise Problem("There is already an article called %s." % path.name)
    path.write_text("Title: %s\nDate: %s\nSummary: \n\n" % (title, datetime.date.today()), encoding="utf-8")
    print("\nCreated %s. Write below the top three lines and save." % path.name)
    print("When it's ready, open Articles.command again and choose Publish.")
    subprocess.run(["open", "-e", str(path)])


def publish():
    branch = git("rev-parse", "--abbrev-ref", "HEAD").strip()
    if branch != LIVE_BRANCH:
        raise Problem('The website folder is on the branch "%s". Articles can only be published from "%s".'
                      % (branch, LIVE_BRANCH))
    live = published()
    missing = [n for n in live if not (HERE / n).exists()]
    if missing:
        raise Problem("A published article's file is missing: %s" % ", ".join(missing))
    waiting = [p for p in sorted(HERE.glob("*.md"))
               if live.get(p.name) != p.read_text(encoding="utf-8")]
    unsent = git("log", "--oneline", "@{upstream}..HEAD").strip()
    if not waiting:
        if unsent:
            print("No new articles, but these changes aren't online yet:\n" + unsent)
            if ask("Put them online now?"):
                send()
        else:
            print("Nothing to publish: there are no drafts or edited articles.")
        return

    path = waiting[0]
    if len(waiting) > 1:
        print("Which one?")
        for i, p in enumerate(waiting, 1):
            print("  %d  %s%s" % (i, p.name, "  (edited)" if p.name in live else ""))
        choice = input("Number: ").strip()
        if not choice.isdigit() or not 1 <= int(choice) <= len(waiting):
            raise Problem("That isn't one of the numbers. Nothing was published.")
        path = waiting[int(choice) - 1]

    text = path.read_text(encoding="utf-8")
    article = Article(path.name, text)
    today = datetime.date.today()
    redated = None
    if path.name not in live and article.date < today:
        if ask("The article is dated %s. Use today's date instead?" % article.day(), True):
            redated = re.sub(r"(?im)^(\s*date\s*:).*$", r"\g<1> %s" % today, text, count=1)
            article = Article(path.name, redated)
    articles = [Article(n, t) for n, t in live.items() if n != path.name] + [article]

    # Preview in a temporary copy, so that saying no leaves the website as it was
    with tempfile.TemporaryDirectory() as temp:
        for item in ROOT.iterdir():
            if item.suffix in (".html", ".css"):
                shutil.copy(str(item), temp)
        shutil.copytree(str(ROOT / "images"), temp + "/images")
        build(articles, Path(temp) / "articles")
        subprocess.run(["open", "%s/articles/%s.html" % (temp, article.slug)])
        print("\n  %s\n  %s\n  %s\n" % (article.title, article.day(), article.summary or "(no summary)"))
        print("A preview is open in your browser.")
        if unsent:
            print("Note: these earlier changes will go online too:\n" + unsent)
        yes = ask("Put it online?")
    if not yes:
        print("Not published. Your article is still saved here as a draft or edit.")
        return

    git("pull", "--ff-only")
    if redated:
        path.write_text(redated, encoding="utf-8")
    files = ["_articles/" + path.name] + build(articles, ROOT / "articles")
    files += ["images/" + i for i in sorted(article.images)]
    git("add", "--", *files)
    git("commit", "-m", ("Update article: " if path.name in live else "Add article: ") + article.title,
        "--", *files)
    send()
    print("%s/articles/%s.html" % (SITE, article.slug))


def send():
    try:
        git("push")
    except Problem as problem:
        raise Problem("Saved on this Mac, but it couldn't be put online. Choose Publish again to retry.\n%s" % problem)
    print("\nDone. It should be online in a minute or two.")


def main():
    command, rest = (sys.argv[1:2] or [""])[0], " ".join(sys.argv[2:])
    if not command:
        print("\n  1  Write a new article\n  2  Publish\n")
        command = input("Choose 1 or 2: ").strip()
    if command in ("1", "new"):
        new(rest)
    elif command in ("2", "publish"):
        publish()
    elif command == "build":  # Regenerate the pages after changing template.html
        build([Article(n, t) for n, t in published().items()], ROOT / "articles")
    else:
        raise Problem("Please choose 1 (new) or 2 (publish).")


if __name__ == "__main__":
    try:
        main()
    except Problem as problem:
        sys.exit("\n%s" % problem)
    except (KeyboardInterrupt, EOFError):
        sys.exit("\nStopped.")
