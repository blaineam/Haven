pluginManagement {
    repositories {
        google {
            content {
                includeGroupByRegex("com\\.android.*")
                includeGroupByRegex("com\\.google.*")
                includeGroupByRegex("androidx.*")
            }
        }
        mavenCentral()
        gradlePluginPortal()
    }
}
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
        // JitPack builds artifacts from GitHub on demand, so it is consulted ONLY for the two libraries
        // that live there (Mp4Composer-android, avif-coder). Without this filter any dependency missing
        // from Google/Maven Central — or a typo in a coordinate — could be served by whoever owns the
        // matching GitHub name.
        maven {
            url = uri("https://jitpack.io")
            content {
                includeGroup("com.github.MasayukiSuda")   // Mp4Composer-android (video filter transcode)
                includeGroup("com.github.awxkee")         // avif-coder (AVIF previews)
            }
        }
    }
}

rootProject.name = "Haven"
include(":app")
