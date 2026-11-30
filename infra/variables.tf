variable "resource_name" {
  type        = string
  description = "cluster name"
}
variable "env_name" {
  type        = string
  description = "environment"
}
variable "node_image" {
  type        = string
  description = " pulling image from local repo"
}