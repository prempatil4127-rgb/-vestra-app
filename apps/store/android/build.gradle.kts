allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
// Mapbox's Flutter plugin (vestra_core's 3D map) expects AGP 9's built-in Kotlin, which this app turns off
// (android.builtInKotlin=false), so give it the Kotlin plugin the other plugins apply themselves.
// shortcut: drop this once the app moves to built-in Kotlin.
subprojects {
    if (name == "mapbox_maps_flutter_mobile") {
        pluginManager.withPlugin("com.android.library") { pluginManager.apply("org.jetbrains.kotlin.android") }
    }
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
