buildscript {
    configurations.all {
        resolutionStrategy.eachDependency {
            val group = requested.group
            val name = requested.name
            when {
                group == "io.netty" &&
                    name.startsWith("netty-") &&
                    !name.startsWith("netty-tcnative") &&
                    !name.startsWith("netty-incubator") -> useVersion("4.1.137.Final")

                group == "org.bouncycastle" &&
                    (name == "bcprov-jdk18on" || name == "bcpkix-jdk18on" || name == "bcutil-jdk18on") ->
                    useVersion("1.87")

                group == "org.jsoup" && name == "jsoup" -> useVersion("1.23.2")
                group == "org.apache.commons" && name == "commons-compress" -> useVersion("1.27.1")
                group == "org.apache.commons" && name == "commons-lang3" -> useVersion("3.18.0")
                group == "commons-io" && name == "commons-io" -> useVersion("2.18.0")
                group == "com.google.protobuf" && name == "protobuf-java" -> useVersion("3.25.8")
                group == "org.jdom" && name == "jdom2" -> useVersion("2.0.6.1")
                group == "org.bitbucket.b_c" && name == "jose4j" -> useVersion("0.9.6")
                group == "com.google.guava" && name == "guava" -> {
                    if (requested.version?.endsWith("-android") == true) {
                        useVersion("33.7.2-android")
                    } else {
                        useVersion("33.7.2-jre")
                    }
                }
            }
        }
    }
}

plugins {
    alias(libs.plugins.android.application) apply false
    alias(libs.plugins.kotlin.android) apply false
    alias(libs.plugins.kotlin.jvm) apply false
    alias(libs.plugins.kotlin.multiplatform) apply false
    alias(libs.plugins.kotlin.compose) apply false
    alias(libs.plugins.kotlin.serialization) apply false
}

allprojects {
    configurations.all {
        resolutionStrategy.eachDependency {
            val group = requested.group
            val name = requested.name
            when {
                group == "io.netty" &&
                    name.startsWith("netty-") &&
                    !name.startsWith("netty-tcnative") &&
                    !name.startsWith("netty-incubator") -> useVersion("4.1.137.Final")

                group == "org.bouncycastle" &&
                    (name == "bcprov-jdk18on" || name == "bcpkix-jdk18on" || name == "bcutil-jdk18on") ->
                    useVersion("1.87")

                group == "org.jsoup" && name == "jsoup" -> useVersion("1.23.2")
                group == "org.apache.commons" && name == "commons-compress" -> useVersion("1.27.1")
                group == "org.apache.commons" && name == "commons-lang3" -> useVersion("3.18.0")
                group == "commons-io" && name == "commons-io" -> useVersion("2.18.0")
                group == "com.google.protobuf" && name == "protobuf-java" -> useVersion("3.25.8")
                group == "org.jdom" && name == "jdom2" -> useVersion("2.0.6.1")
                group == "org.bitbucket.b_c" && name == "jose4j" -> useVersion("0.9.6")
                group == "com.google.guava" && name == "guava" -> {
                    if (requested.version?.endsWith("-android") == true) {
                        useVersion("33.7.2-android")
                    } else {
                        useVersion("33.7.2-jre")
                    }
                }
            }
        }
    }
}
