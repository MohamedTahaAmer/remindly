import fs from "node:fs"
import path from "node:path"
import { Readable } from "node:stream"
import { pipeline } from "node:stream/promises"
import { TRPCError } from "@trpc/server"

import { serverConfig } from "@remindly/config"
import { EXT_TO_MIME, isVideoName } from "./pasted-images.constants.ts"

/**
 * Image paste box (/pi). Files live outside the app build on this machine's
 * disk, in PHOTOS_BASE_DIR (falling back to _local/pasted-images). Videos live
 * in the Bunny Stream library (BUNNY_VIDEO_*) instead: uploads move there once
 * saved, and _local/bunny-videos.json maps each name to its Bunny guid.
 */
export class PastedImagesService {
	private get dir() {
		return serverConfig.pastedImagesDir
	}

	private bunnyVideos(): Record<string, string> {
		try {
			return JSON.parse(fs.readFileSync(serverConfig.bunnyVideosMapPath, "utf8"))
		} catch {
			return {}
		}
	}

	/** null for names that fail the traversal guard or don't exist. */
	fileOf(name: string): string | null {
		const file = path.join(this.dir, name)
		if (name.includes("/") || name.includes("..") || !fs.existsSync(file)) return null
		return file
	}

	/** The Bunny CDN copy of a moved video (its original bytes, named by the pull zone's dl_filename edge rule), or null. */
	bunnyUrlOf(name: string): string | null {
		const guid = this.bunnyVideos()[name]
		if (!guid || !serverConfig.bunnyVideoCdnHost) return null
		return `https://${serverConfig.bunnyVideoCdnHost}/${guid}/original?dl_filename=${encodeURIComponent(name)}`
	}

	list(): Array<string> {
		fs.mkdirSync(this.dir, { recursive: true })
		const onDisk = fs
			.readdirSync(this.dir)
			.filter((name) => path.extname(name).slice(1) in EXT_TO_MIME)
			.map((name) => ({ name, mtime: fs.statSync(path.join(this.dir, name)).mtimeMs }))
		const local = new Set(onDisk.map((f) => f.name))
		const moved = Object.keys(this.bunnyVideos())
			.filter((name) => !local.has(name))
			.map((name) => ({ name, mtime: stampOf(name) }))
		return [...onDisk, ...moved].sort((a, b) => b.mtime - a.mtime).map((f) => f.name)
	}

	/**
	 * Streams the body to disk (videos can be large); false — and nothing kept — when it was empty.
	 * Videos then move to the Bunny library and leave the disk; if Bunny fails they stay served from disk.
	 */
	async save(name: string, body: ReadableStream): Promise<boolean> {
		fs.mkdirSync(this.dir, { recursive: true })
		const file = path.join(this.dir, name)
		await pipeline(Readable.fromWeb(body as never), fs.createWriteStream(file))
		if (fs.statSync(file).size === 0) {
			fs.unlinkSync(file)
			return false
		}
		if (isVideoName(name) && serverConfig.bunnyVideoLibraryApiKey) {
			try {
				await this.moveToBunny(name, file)
			} catch (error) {
				console.error(`pasted video ${name} stays on disk, bunny upload failed:`, error)
			}
		}
		return true
	}

	private async moveToBunny(name: string, file: string) {
		const { bunnyVideoLibraryId: lib, bunnyVideoLibraryApiKey: key } = serverConfig
		const api = `https://video.bunnycdn.com/library/${lib}/videos`
		const created = await fetch(api, {
			method: "POST",
			headers: { AccessKey: key, "Content-Type": "application/json" },
			body: JSON.stringify({ title: name }),
		})
		if (!created.ok) throw new Error(`create failed (${created.status})`)
		const { guid } = (await created.json()) as { guid: string }
		const uploaded = await fetch(`${api}/${guid}`, {
			method: "PUT",
			headers: { AccessKey: key, "Content-Length": String(fs.statSync(file).size) },
			body: Readable.toWeb(fs.createReadStream(file)) as ReadableStream,
			duplex: "half",
		} as RequestInit)
		if (!uploaded.ok) throw new Error(`upload failed (${uploaded.status})`)
		this.writeBunnyVideos({ ...this.bunnyVideos(), [name]: guid })
		fs.unlinkSync(file)
	}

	private writeBunnyVideos(videos: Record<string, string>) {
		fs.writeFileSync(serverConfig.bunnyVideosMapPath, JSON.stringify(videos, null, 1))
	}

	async delete(name: string) {
		const file = this.fileOf(name)
		const videos = this.bunnyVideos()
		const guid = videos[name]
		if (!file && !guid) throw new TRPCError({ code: "NOT_FOUND", message: "image not found" })
		if (guid) {
			const { bunnyVideoLibraryId: lib, bunnyVideoLibraryApiKey: key } = serverConfig
			const res = await fetch(`https://video.bunnycdn.com/library/${lib}/videos/${guid}`, { method: "DELETE", headers: { AccessKey: key } })
			if (!res.ok && res.status !== 404) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: `bunny delete failed (${res.status})` })
			delete videos[name]
			this.writeBunnyVideos(videos)
		}
		if (file) fs.unlinkSync(file)
		return { ok: true } as const
	}
}

/** Upload time from our own naming scheme (vid-YYYYMMDD-HHMMSS-…), 0 for other names. */
function stampOf(name: string): number {
	const m = /^(?:img|vid)-(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})-/.exec(name)
	return m ? Date.UTC(+m[1], +m[2] - 1, +m[3], +m[4], +m[5], +m[6]) : 0
}

export const pastedImagesService = new PastedImagesService()
